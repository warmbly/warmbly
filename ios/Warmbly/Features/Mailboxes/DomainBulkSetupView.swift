import SwiftUI
import UIKit

/// Tracking hosts and root redirects for many sending domains, each with its own host, website and server when needed.
struct DomainBulkSetupView: View {
    @Environment(AppEnvironment.self) private var env
    let domains: [WorkspaceDocument]
    /// Names chosen in the list, picked on arrival; nil starts with nothing picked.
    var preselected: [String]?
    /// Which parts start on, as the dashboard's Tracking and Redirect actions open it; nil keeps the defaults.
    var parts: Set<DomainBulkPart.Kind>?

    @State private var selected: [String] = []
    @State private var shared = DomainBulkShared()
    @State private var own: [String: DomainBulkChoice] = [:]
    @State private var cloud = RedirectCloud()
    @State private var run = DomainBulkRun()
    @State private var review: DomainBulkReview.Snapshot?
    @State private var detail: String?
    @State private var outcomeDetail: String?
    @State private var attentionOnly = false
    @State private var failedOnly = false
    @State private var includeUnconfirmed = false
    @State private var seeded = false

    /// Domains the workspace can put DNS on; the rest keep the shared tracking host.
    private var usable: [WorkspaceDocument] { domains.filter { !SendingDomain.noDNSControl($0.text("domain")) } }

    private var pickedRows: [WorkspaceDocument] {
        let set = Set(selected)
        return usable.filter { set.contains($0.text("domain").lowercased()) }
    }

    private var items: [DomainBulkItem] { DomainBulk.items(rows: pickedRows, shared: shared, own: own, cloud: cloud) }

    var body: some View {
        Form {
            if !env.session.canAct(.manageEmails) {
                Section {
                    Text(env.session.workspaceWritable ? "Your role cannot change sending domains in this workspace."
                        : "This workspace is paused by its reseller, so its domains cannot be changed.")
                        .foregroundStyle(WTheme.inkSecondary)
                }
            } else if run.phase == .idle {
                form(items)
            } else {
                progress
                results
            }
        }
        .navigationTitle("Set up domains")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(run.running)
        .toolbar {
            if run.running {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Stop", role: .destructive) { run.stop() }.disabled(run.phase == .stopping)
                }
            }
        }
        .onAppear(perform: seed)
        .sheet(item: Binding(get: { detail.map(BulkID.init) }, set: { detail = $0?.id })) { id in
            NavigationStack {
                DomainBulkDomainSheet(domain: id.id, rows: pickedRows, shared: shared, own: $own, cloud: cloud)
            }
        }
        .sheet(item: Binding(get: { outcomeDetail.map(BulkID.init) }, set: { outcomeDetail = $0?.id })) { id in
            NavigationStack { DomainBulkOutcomeSheet(outcome: run.outcomes[id.id]) }
        }
        .sheet(item: $review) { snapshot in
            NavigationStack {
                DomainBulkReview(snapshot: snapshot) {
                    review = nil
                    guard snapshot.access == env.session.shellIdentity, snapshot.org == env.session.currentOrgID else {
                        run = DomainBulkRun()
                        return
                    }
                    let next = DomainBulkRun()
                    run = next
                    next.start(snapshot.jobs, confirmedAccess: snapshot.access, session: env.session, api: env.api)
                }
            }
        }
        .sheet(isPresented: $run.needsReauth, onDismiss: { run.reauthDismissed() }) {
            ReauthSheet(reason: "Setting up these domains needs a recent sign-in.", actionTitle: "Confirm and continue") {
                run.resumeAfterReauth()
            }
        }
        .interactiveDismissDisabled(run.running)
        .onChange(of: env.session.currentOrgID) { run.stop(); review = nil }
        .onChange(of: env.session.shellIdentity) { review = nil }
        .onChange(of: cloud) { if shared.server == "cloud" && !cloud.canServe { shared.server = nil } }
        .onDisappear { run.stop() }
        .redirectCloud($cloud, env: env)
        .storeWorkspaceBound()
    }

    private func seed() {
        guard !seeded else { return }
        seeded = true
        shared.url = Self.commonWebsite(usable)
        if let preselected {
            let names = Set(preselected.map { $0.lowercased() })
            selected = usable.map { $0.text("domain").lowercased() }.filter(names.contains)
        }
        if let parts {
            shared.track = parts.contains(.tracking)
            shared.redirect = parts.contains(.redirect)
        }
    }

    /// The website most domains already send visitors to, as the dashboard offers it.
    static func commonWebsite(_ rows: [WorkspaceDocument]) -> String {
        var counts: [String: Int] = [:]
        for row in rows {
            let url = row.object("redirect").text("target_url", row.object("vendor_domain").text("forwarding"))
            if !url.isEmpty { counts[url, default: 0] += 1 }
        }
        return counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key ?? ""
    }

    // MARK: Form

    @ViewBuilder private func form(_ items: [DomainBulkItem]) -> some View {
        let liveCount = pickedRows.filter { SendingDomain.trackingState($0) == "live" }.count
        let tracked = items.filter(\.track)
        let redirected = items.filter(\.redirect)
        Section {
            WorkspaceChecks(title: "Domains", options: usable.map { ($0.text("domain").lowercased(), $0.text("domain")) }, selected: $selected)
            Button("Select domains still on the shared host") {
                selected = usable.filter { ["none", "partial"].contains(SendingDomain.trackingState($0)) }.map { $0.text("domain").lowercased() }
            }
            Button("Select every domain") { selected = usable.map { $0.text("domain").lowercased() } }
                .disabled(selected.count == usable.count)
        } footer: {
            let skipped = domains.count - usable.count
            if skipped > 0 { Text("\(skipped) \(skipped == 1 ? "domain takes" : "domains take") no DNS changes and \(skipped == 1 ? "keeps" : "keep") the shared tracking host.") }
        }

        Section {
            Toggle("Own tracking host", isOn: $shared.track)
            if shared.track {
                LabeledContent("Subdomain") {
                    TextField("link", text: $shared.label)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.asciiCapable)
                        .multilineTextAlignment(.trailing)
                }
                if let problem = DomainBulk.labelProblem(shared.label) { Text(problem).font(.subheadline).foregroundStyle(WTheme.warning) }
                if liveCount > 0 {
                    Toggle("Also replace \(liveCount) verified \(liveCount == 1 ? "host" : "hosts")", isOn: $shared.replaceLive)
                }
            }
        } header: {
            Text("Tracking")
        } footer: {
            Text(coverage(total: tracked.count, vendor: tracked.filter(\.vendorCNAME).count,
                          vendorText: "the inbox vendor adds the CNAME",
                          selfText: "need a CNAME you add; links switch over once it resolves")
                 + (liveCount > 0 && !shared.replaceLive ? " Domains with a verified host keep it unless you turn on replacing or change one below." : ""))
        }

        Section {
            Toggle("Redirect the root to a website", isOn: $shared.redirect)
            if shared.redirect {
                TextField("https://yourcompany.com", text: $shared.url)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                if !shared.url.trimmedField.isEmpty, let problem = SendingDomain.redirectTargetProblem(shared.url, domain: "") {
                    Text(problem).font(.subheadline).foregroundStyle(WTheme.warning)
                }
                if cloud.choosable {
                    Picker("Served from", selection: $shared.server) {
                        Text("Keep each domain's server").tag(String?.none)
                        Text("This server").tag(String?.some("instance"))
                        if cloud.canServe { Text("Warmbly Cloud").tag(String?.some("cloud")) }
                    }
                }
            }
        } header: {
            Text("Website redirect")
        } footer: {
            let selfServed = redirected.filter { !$0.vendorForwards }
            let places = redirected.filter(\.takesCloudPlace).count
            Text(coverage(total: redirected.count, vendor: redirected.count - selfServed.count,
                          vendorText: "the inbox vendor forwards the root",
                          selfText: "need DNS records you add, listed on each domain afterwards")
                 + (cloud.choosable ? " Warmbly Cloud has room for \(cloud.room) more; this uses \(places)." : "")
                 + " Usually your main website. A website on a domain you do not send from asks for one TXT record there once.")
        }

        if !items.isEmpty { perDomain(items) }

        Section {
            let issue = planIssue(items)
            Button {
                let snapshot = DomainBulkReview.Snapshot(items: items.filter(\.active), jobs: DomainBulk.jobs(items.filter(\.active)),
                                                         cloud: cloud, access: env.session.shellIdentity, org: env.session.currentOrgID)
                review = snapshot
            } label: {
                Label("Review \(items.filter(\.active).count) domains", systemImage: "checklist")
            }
            .disabled(issue != nil)
            if let issue { Text(issue).font(.subheadline).foregroundStyle(WTheme.warning) }
        } footer: {
            Text("Nothing is sent until you confirm the review.")
        }
    }

    private func coverage(total: Int, vendor: Int, vendorText: String, selfText: String) -> String {
        guard total > 0 else { return "No selected domain gets this." }
        var parts: [String] = []
        if vendor > 0 { parts.append("On \(vendor) of \(total), \(vendorText).") }
        if total - vendor > 0 { parts.append("\(total - vendor) \(total - vendor == 1 ? "domain" : "domains") \(selfText).") }
        return parts.joined(separator: " ")
    }

    private func planIssue(_ items: [DomainBulkItem]) -> String? {
        if items.isEmpty { return "Pick at least one domain." }
        if !items.contains(where: \.active) { return "Turn on a tracking host or a redirect for at least one domain." }
        let attention = items.filter(\.needsAttention).count
        if attention > 0 { return "\(attention) \(attention == 1 ? "domain needs" : "domains need") attention below." }
        return nil
    }

    @ViewBuilder private func perDomain(_ items: [DomainBulkItem]) -> some View {
        let attention = items.filter(\.needsAttention).count
        let shown = attentionOnly ? items.filter(\.needsAttention) : items
        Section {
            if items.count > 6 || attention > 0 {
                Toggle("Only domains that need attention (\(attention))", isOn: $attentionOnly)
            }
            ForEach(shown) { item in
                Button { detail = item.domain } label: { domainRow(item) }
                    .buttonStyle(.plain)
            }
        } header: {
            Text("Each domain · \(items.count)")
        } footer: {
            Text("Tap a domain to give it its own host, website or server, or to leave one part off.")
        }
    }

    private func domainRow(_ item: DomainBulkItem) -> some View {
        let symbol = item.needsAttention ? "exclamationmark.triangle.fill" : !item.active ? "minus.circle" : item.customized ? "slider.horizontal.3" : "checkmark.circle"
        let color = item.needsAttention ? WTheme.warning : item.active ? WTheme.accentDeep : WTheme.inkSecondary
        return HStack {
            WorkspaceRow(item.domain, item.needsAttention ? item.problems[0] : item.summary, symbol: symbol, color: color,
                         value: item.customized ? "Own" : "")
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
                .accessibilityHidden(true)
        }
        .accessibilityHint("Opens this domain's choices")
    }

    // MARK: Progress and results

    @ViewBuilder private var progress: some View {
        Section {
            if run.running {
                ProgressView(value: Double(run.sent), total: Double(max(run.total, 1))) {
                    Text(run.phase == .stopping ? "Stopping after this request…" : run.phase == .paused ? "Waiting for a recent sign-in" : "Request \(min(run.sent + 1, run.total)) of \(run.total)")
                }
                Button("Stop after this request", systemImage: "stop.circle", role: .destructive) { run.stop() }
                    .disabled(run.phase == .stopping)
            } else {
                LabeledContent("Requests sent", value: "\(run.sent) of \(run.total)")
                if let reason = run.stopReason { Text(reason).font(.subheadline).foregroundStyle(WTheme.warning) }
                if run.rereading { HStack { Text("Reading the domains again…").foregroundStyle(WTheme.inkSecondary); Spacer(); ProgressView() } }
                if let issue = run.rereadIssue { Text(issue).font(.subheadline).foregroundStyle(WTheme.warning) }
            }
        } header: {
            Text(run.running ? "Setting up" : "Finished")
        } footer: {
            if run.running { Text("Each request covers up to \(DomainBulk.chunk) domains and can take up to three minutes while vendors answer.") }
        }
        if !run.results.isEmpty { tally }
    }

    @ViewBuilder private var tally: some View {
        let parts = run.results.flatMap(\.parts)
        let counts: [(String, Int)] = [
            ("Verified", parts.filter { $0.state == .applied && $0.status == "Verified" }.count),
            ("Done by the vendor", parts.filter { $0.state == .applied && $0.result.text("via") == "vendor" && !$0.result.flag("verified") && !$0.result.flag("reviewed") }.count),
            ("Pending vendor review", parts.filter { $0.state == .applied && $0.result.flag("reviewed") }.count),
            ("DNS records to add", parts.filter { $0.state == .applied && !$0.result.flag("verified") && $0.result.text("via") != "vendor" }.count),
            ("Refused", parts.filter { $0.state == .refused }.count),
            ("Not confirmed", parts.filter { $0.state == .unknown && !$0.confirmedByReread }.count),
            ("In place after re-check", parts.filter(\.confirmedByReread).count),
            ("Not sent", parts.filter { $0.state == .notSent }.count),
        ]
        Section("Changes") {
            ForEach(counts.filter { $0.1 > 0 }, id: \.0) { LabeledContent($0.0, value: "\($0.1)") }
            let cnames = run.results.compactMap(\.tracking).filter { $0.state == .applied && !$0.result.flag("verified") && $0.result.text("via") == "dns" && !$0.result.text("cname_target").isEmpty }
            if !run.running && !cnames.isEmpty {
                Button("Copy \(cnames.count) CNAME \(cnames.count == 1 ? "record" : "records")", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = cnames.map { "\($0.result.text("host"))\tCNAME\t\($0.result.text("cname_target"))" }.joined(separator: "\n")
                }
            }
        }
    }

    @ViewBuilder private var results: some View {
        let failed = run.failedRows
        let shown = failedOnly ? failed : run.results
        if !run.results.isEmpty {
            Section {
                if !failed.isEmpty { Toggle("Only domains that need a look (\(failed.count))", isOn: $failedOnly) }
                ForEach(shown) { outcome in
                    Button { outcomeDetail = outcome.domain } label: { outcomeRow(outcome) }
                        .buttonStyle(.plain)
                }
            } header: {
                Text("Domains")
            }
        }
        if !run.running {
            let unconfirmed = run.results.filter(\.unconfirmed).count
            let retry = run.retryJobs(includeUnconfirmed: includeUnconfirmed)
            Section {
                if unconfirmed > 0 {
                    Toggle("Include \(unconfirmed) not confirmed", isOn: $includeUnconfirmed)
                }
                if !retry.isEmpty {
                    Button("Review a retry of the failed changes", systemImage: "arrow.clockwise") {
                        let names = Set(retry.flatMap(\.domains))
                        // The review shows exactly what the retry sends, not what the choices would resolve to now.
                        let retryItems = DomainBulk.items(rows: usable.filter { names.contains($0.text("domain").lowercased()) },
                                                          shared: shared, own: own, cloud: cloud).map { item in
                            var item = item
                            item.track = false
                            item.redirect = false
                            for job in retry {
                                guard let value = job.values.first(where: { $0.0 == item.domain })?.1 else { continue }
                                if job.kind == .tracking { item.track = true; item.host = value } else { item.redirect = true; item.url = value; item.server = job.server }
                            }
                            return item
                        }
                        review = DomainBulkReview.Snapshot(items: retryItems, jobs: retry, cloud: cloud,
                                                           access: env.session.shellIdentity, org: env.session.currentOrgID, retry: true)
                    }
                }
                Button("Check the domains again", systemImage: "arrow.triangle.2.circlepath") { Task { await run.reread() } }
                    .disabled(run.rereading)
                Button("Change the choices", systemImage: "slider.horizontal.3") { run = DomainBulkRun() }
            } footer: {
                Text(unconfirmed > 0
                     ? "Not confirmed means no answer arrived for that change, so it may already be in place. Open those domains or check again before repeating them. Changes that worked are never sent again."
                     : "Only what failed is sent again, with the same host, website and server. Changes that worked are never repeated.")
            }
        }
    }

    private func outcomeRow(_ outcome: DomainBulkOutcome) -> some View {
        let unknown = outcome.unconfirmed
        let failed = outcome.failed
        let line = outcome.parts.map { "\($0.kind == .tracking ? "Tracking" : "Redirect"): \($0.status)" }.joined(separator: " · ")
        return HStack {
            WorkspaceRow(outcome.domain, line,
                         symbol: unknown ? "questionmark.circle" : failed ? "exclamationmark.triangle" : "checkmark.circle",
                         color: failed ? WTheme.warning : WTheme.positive)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(WTheme.inkTertiary)
                .accessibilityHidden(true)
        }
    }
}

/// A sheet identifier for one domain.
private struct BulkID: Identifiable { let id: String }

// MARK: - One domain's choices

private struct DomainBulkDomainSheet: View {
    @Environment(\.dismiss) private var dismiss
    let domain: String
    let rows: [WorkspaceDocument]
    let shared: DomainBulkShared
    @Binding var own: [String: DomainBulkChoice]
    let cloud: RedirectCloud

    private var item: DomainBulkItem? {
        DomainBulk.items(rows: rows.filter { $0.text("domain").lowercased() == domain }, shared: shared, own: own, cloud: cloud).first
    }

    private func set(_ change: (inout DomainBulkChoice) -> Void) {
        var choice = own[domain] ?? DomainBulkChoice()
        change(&choice)
        own[domain] = choice.isEmpty ? nil : choice
    }

    var body: some View {
        Form {
            if let item {
                Section("Today") {
                    LabeledContent("Tracking", value: SendingDomain.trackingLabel(item.row))
                    LabeledContent("Redirect", value: SendingDomain.redirectLabel(item.row))
                    if !item.currentServer.isEmpty {
                        LabeledContent("Served from", value: item.currentServer == "cloud" ? "Warmbly Cloud" : "This server")
                    }
                    if !SendingDomain.vendor(item.row).isEmpty { LabeledContent("Inbox vendor", value: item.vendorName) }
                }
                Section {
                    Toggle("Set a tracking host", isOn: Binding(get: { item.track }, set: { on in set { $0.track = on } }))
                    if item.track {
                        TextField("link.\(domain)", text: Binding(get: { item.host }, set: { text in set { $0.host = text.lowercased() } }))
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        if let problem = item.hostProblem { Text(problem).font(.subheadline).foregroundStyle(WTheme.warning) }
                        if item.replacesLiveHost {
                            Text("Replaces the verified host \(item.currentHost), which this domain's mailboxes use now.")
                                .font(.subheadline).foregroundStyle(WTheme.warning)
                        }
                        Text(item.vendorCNAME ? "\(item.vendorName) adds the CNAME." : "You add the CNAME at the domain's DNS provider.")
                            .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    }
                } header: {
                    Text("Tracking host")
                }
                Section {
                    Toggle("Redirect the root", isOn: Binding(get: { item.redirect }, set: { on in set { $0.redirect = on } }))
                    if item.redirect {
                        TextField(shared.url.isEmpty ? "https://yourcompany.com" : shared.url,
                                  text: Binding(get: { own[domain]?.url ?? shared.url }, set: { text in set { $0.url = text } }))
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        if let problem = item.urlProblem { Text(problem).font(.subheadline).foregroundStyle(WTheme.warning) }
                        if item.vendorForwards {
                            Text(item.vendorReviewed ? "\(item.vendorName) forwards it after its staff review the change." : "\(item.vendorName) forwards it; nothing to add.")
                                .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        } else if cloud.choosable {
                            Picker("Served from", selection: Binding(get: { item.server }, set: { pick in set { $0.server = pick } })) {
                                Text("This server").tag("instance")
                                if cloud.open(current: item.currentServer) || item.server == "cloud" { Text("Warmbly Cloud").tag("cloud") }
                            }
                            if let problem = item.serverProblem { Text(problem).font(.subheadline).foregroundStyle(WTheme.warning) }
                            if item.movesLiveRedirect {
                                Text("Its live redirect moves, so its root records change and it pauses until the new ones are in place.")
                                    .font(.subheadline).foregroundStyle(WTheme.warning)
                            }
                        }
                        if item.turnsOnWWW { Text("www.\(domain) is redirected too.").font(.subheadline).foregroundStyle(WTheme.inkSecondary) }
                    }
                } header: {
                    Text("Website redirect")
                }
                if item.customized {
                    Section {
                        Button("Use the shared choices", systemImage: "arrow.uturn.backward") { own[domain] = nil }
                    }
                }
            } else {
                Text("This domain is no longer selected.").foregroundStyle(WTheme.inkSecondary)
            }
        }
        .navigationTitle(domain)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}

// MARK: - Review

struct DomainBulkReview: View {
    struct Snapshot: Identifiable {
        let id = UUID()
        let items: [DomainBulkItem]
        let jobs: [DomainBulkJob]
        let cloud: RedirectCloud
        /// The member's access and workspace when the review opened; confirming elsewhere sends nothing.
        let access: String
        let org: String?
        var retry = false
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let snapshot: Snapshot
    let confirm: () -> Void

    private var asked: Set<String> { Set(snapshot.jobs.flatMap(\.domains)) }
    private var trackingDomains: Set<String> { Set(snapshot.jobs.filter { $0.kind == .tracking }.flatMap(\.domains)) }
    private var redirectDomains: Set<String> { Set(snapshot.jobs.filter { $0.kind == .redirect }.flatMap(\.domains)) }

    var body: some View {
        let items = snapshot.items.filter { asked.contains($0.domain) }
        let tracked = items.filter { trackingDomains.contains($0.domain) }
        let redirected = items.filter { redirectDomains.contains($0.domain) }
        let replacing = tracked.filter(\.replacesLiveHost)
        let moving = redirected.filter(\.movesLiveRedirect)
        let retargeted = redirected.filter(\.changesLiveTarget)
        let www = redirected.filter(\.turnsOnWWW)
        Form {
            Section {
                LabeledContent("Domains", value: "\(asked.count)")
                LabeledContent("Requests", value: "\(snapshot.jobs.count)")
                if !tracked.isEmpty {
                    LabeledContent("Tracking hosts", value: "\(tracked.count)")
                    let vendor = tracked.filter(\.vendorCNAME).count
                    if vendor > 0 { LabeledContent("CNAME added by the vendor", value: "\(vendor)") }
                }
                if !redirected.isEmpty {
                    LabeledContent("Redirects", value: "\(redirected.count)")
                    let vendor = redirected.filter(\.vendorForwards)
                    if !vendor.isEmpty { LabeledContent("Forwarded by the vendor", value: "\(vendor.count)") }
                    if snapshot.cloud.choosable {
                        let cloud = redirected.filter { !$0.vendorForwards && $0.server == "cloud" }.count
                        LabeledContent("From Warmbly Cloud", value: "\(cloud)")
                        LabeledContent("From this server", value: "\(redirected.filter { !$0.vendorForwards && $0.server == "instance" }.count)")
                    }
                }
            } header: {
                Text(snapshot.retry ? "Retry" : "What changes")
            } footer: {
                Text("Vendors holding a domain may change its DNS or forwarding. Everything else waits for the records you add.")
            }
            if !replacing.isEmpty {
                liveSection("Verified tracking hosts replaced", replacing.map { "\($0.domain): \($0.currentHost) → \($0.host)" },
                            footer: "Links in new mail use the new host once its CNAME resolves; links already sent keep working.")
            }
            if !moving.isEmpty {
                liveSection("Live redirects that move", moving.map { "\($0.domain): \($0.currentServer == "cloud" ? "Warmbly Cloud" : "this server") → \($0.server == "cloud" ? "Warmbly Cloud" : "this server")" },
                            footer: "Their root records change, so each pauses until the new records are in place.")
            }
            if !retargeted.isEmpty {
                liveSection("Live redirects sent somewhere new", retargeted.map { "\($0.domain): \(SendingDomain.short($0.currentRedirect.text("target_url"))) → \(SendingDomain.short($0.url))" },
                            footer: "Visitors go to the new website once the change is saved.")
            }
            if !www.isEmpty {
                liveSection("www added", www.map { "www.\($0.domain)" }, footer: "Setting up several domains always redirects www as well.")
            }
            Section("Every domain") {
                ForEach(items) { item in
                    DisclosureGroup {
                        if trackingDomains.contains(item.domain) { LabeledContent("Tracking host", value: item.host) }
                        if redirectDomains.contains(item.domain) {
                            LabeledContent("Website", value: item.url)
                            LabeledContent("Done by", value: item.vendorForwards ? item.vendorName : item.server == "cloud" ? "Warmbly Cloud" : item.server == "instance" ? "This server" : "Its current server")
                        }
                    } label: {
                        Text(item.domain).font(.subheadline.weight(.medium))
                    }
                }
            }
            Section {
                Button {
                    dismiss()
                    confirm()
                } label: {
                    Label("Apply to \(asked.count) \(asked.count == 1 ? "domain" : "domains")", systemImage: "checkmark.circle.fill")
                }
                .disabled(snapshot.access != env.session.shellIdentity || snapshot.org != env.session.currentOrgID)
            } footer: {
                if snapshot.access != env.session.shellIdentity || snapshot.org != env.session.currentOrgID {
                    Text(WorkspaceAsk<Void>.outdated)
                }
            }
        }
        .navigationTitle(snapshot.retry ? "Review retry" : "Review")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }

    private func liveSection(_ title: String, _ lines: [String], footer: String) -> some View {
        Section {
            ForEach(lines, id: \.self) { Text($0).font(.subheadline) }
        } header: {
            Label(title, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
        } footer: {
            Text(footer)
        }
    }
}

// MARK: - One domain's outcome

private struct DomainBulkOutcomeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let outcome: DomainBulkOutcome?

    var body: some View {
        Form {
            if let outcome {
                ForEach(outcome.parts, id: \.kind) { part in
                    Section(part.kind == .tracking ? "Tracking host" : "Website redirect") {
                        LabeledContent("Status", value: part.status)
                        LabeledContent(part.kind == .tracking ? "Asked for" : "Website", value: part.asked)
                        if !part.server.isEmpty { LabeledContent("Server", value: part.server == "cloud" ? "Warmbly Cloud" : "This server") }
                        if part.state == .applied {
                            let via = part.result.text("via")
                            LabeledContent("Done by", value: via == "vendor" ? "The inbox vendor" : via == "cloud" ? "Warmbly Cloud, once its records are added" : "You, at the DNS provider")
                            if part.kind == .tracking && part.result.int("mailboxes") > 0 { LabeledContent("Mailboxes", value: "\(part.result.int("mailboxes"))") }
                            if part.kind == .tracking && !part.result.flag("verified") && !part.result.text("cname_target").isEmpty {
                                DomainDNSRecordRow(record: ["type": .string("CNAME"), "purpose": .string("tracking"),
                                                            "name": part.result["host"] ?? .string(""), "value": part.result["cname_target"] ?? .string("")])
                            }
                            if part.kind == .redirect && via != "vendor" && !part.result.flag("verified") {
                                Text("Open the domain for the records to add.").font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                            }
                        }
                        if !part.message.isEmpty {
                            Text(part.message).font(.subheadline)
                                .foregroundStyle(part.state == .applied ? WTheme.inkSecondary : WTheme.warning)
                        }
                        if part.state == .unknown {
                            Text(part.confirmedByReread ? "No answer arrived, but reading the domain again shows this in place."
                                 : "No answer arrived for this change. Open the domain to see whether it is in place before repeating it.")
                                .font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                        }
                    }
                }
                Section {
                    NavigationLink("Open \(outcome.domain)") { SendingDomainDetail(domain: outcome.domain) }
                }
            }
        }
        .navigationTitle(outcome?.domain ?? "Domain")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}

import Foundation
import SwiftUI
import UIKit

/// The selection actions the dashboard's `DomainSelectionBar` and `RedirectRescue` run on sending domains.
enum DomainSelectionAction: String {
    case check, clearTracking, removeRedirects, serveFromCloud

    var title: String {
        switch self {
        case .check: "Check DNS now"
        case .clearTracking: "Clear tracking host"
        case .removeRedirects: "Remove redirects"
        case .serveFromCloud: "Serve from Warmbly Cloud"
        }
    }

    var destructive: Bool { self != .check }
    /// Cloud moves go one at a time, as on the web: each is a round trip to Cloud and one refusal must not stop the rest.
    var limit: Int { self == .serveFromCloud ? 1 : 4 }
}

/// An action the member chose, with the rows exactly as they were on screen.
struct DomainActionRequest: Identifiable {
    let id = UUID()
    let action: DomainSelectionAction
    let rows: [WorkspaceDocument]
}

/// The steps an action takes on the chosen rows, and every chosen domain it leaves out with why.
struct DomainActionPlan {
    var steps: [DomainStep] = []
    var omitted: [(domain: String, reason: String)] = []

    var mailboxes: Int { Dictionary(steps.map { ($0.key, $0.mailboxes) }, uniquingKeysWith: { a, _ in a }).values.reduce(0, +) }
    var domains: Int { Set(steps.map(\.key)).count }

    static func make(_ action: DomainSelectionAction, rows: [WorkspaceDocument]) -> DomainActionPlan {
        var plan = DomainActionPlan()
        // One row per domain; a name repeated with different settings is left out rather than guessed.
        var seen = Set<String>()
        let index = DomainStep.index(rows)
        for raw in rows {
            let key = DomainStep.normalize(raw.text("domain"))
            guard !key.isEmpty else {
                plan.omitted.append(("Unnamed row", "It has no domain name."))
                continue
            }
            guard seen.insert(key).inserted else { continue }
            guard case .row(let row) = index[key] ?? .absent else {
                plan.omitted.append((raw.text("domain"), "It is listed more than once with different settings. Read the list again."))
                continue
            }
            let domain = row.text("domain")
            switch action {
            case .check:
                var any = false
                if let step = DomainStep.make(.recheckTracking, row) {
                    plan.steps.append(step)
                    any = true
                } else if row.rows("tracking_domains").contains(where: { !$0.flag("verified") }) {
                    plan.omitted.append((domain, "Several tracking hosts, or mailboxes without one, wait for DNS. Open the domain to check them."))
                    any = true
                }
                if let step = DomainStep.make(.verifyRedirect, row) {
                    plan.steps.append(step)
                    any = true
                }
                if !any { plan.omitted.append((domain, "Nothing on it is waiting for DNS.")) }
            case .clearTracking:
                if let step = DomainStep.make(.clearTracking, row) { plan.steps.append(step) } else { plan.omitted.append((domain, "It has no tracking host.")) }
            case .removeRedirects:
                if let step = DomainStep.make(.deleteRedirect, row) ?? DomainStep.make(.unforward, row) {
                    plan.steps.append(step)
                } else if !row.object("vendor_domain").text("forwarding").isEmpty {
                    plan.omitted.append((domain, "\(SendingDomain.vendor(row).workspaceLabel) does not remove forwarding through its API, so it stays as it is."))
                } else {
                    plan.omitted.append((domain, "It does not redirect anywhere."))
                }
            case .serveFromCloud:
                if let step = DomainStep.make(.serveFromCloud, row) {
                    plan.steps.append(step)
                } else if ["edge_record", "edge_inactive"].contains(row.object("redirect").object("reach").text("hint")) {
                    plan.omitted.append((domain, "Cloudflare refuses its records, which is fixed in DNS, not by moving it."))
                } else {
                    plan.omitted.append((domain, "Its redirect reaches visitors or is not served from this server."))
                }
            }
        }
        return plan
    }
}

// MARK: - Review, progress and results

struct DomainActionSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let action: DomainSelectionAction
    let cloud: RedirectCloud
    /// Domains whose every step went through, once the run ends.
    let finished: (Set<String>) -> Void

    @State private var plan: DomainActionPlan
    /// Cloud moves the member picked, by step id; never a silent prefix of the blocked list.
    @State private var picks: Set<String>
    @State private var run = DomainSelectionRun()
    @State private var asked: WorkspaceAsk<Void>?
    @State private var includeUnconfirmed = false
    @State private var retry = false
    /// Domains (as listed) with an earlier step left unresolved, which a later run's success must not clear.
    @State private var carried: Set<String> = []
    @State private var retryIssue: String?
    @State private var retryBusy = false

    init(request: DomainActionRequest, cloud: RedirectCloud, finished: @escaping (Set<String>) -> Void) {
        action = request.action
        self.cloud = cloud
        self.finished = finished
        let plan = DomainActionPlan.make(request.action, rows: request.rows)
        _plan = State(initialValue: plan)
        _picks = State(initialValue: Self.defaultPicks(plan, cloud: cloud, action: request.action))
    }

    private static func defaultPicks(_ plan: DomainActionPlan, cloud: RedirectCloud, action: DomainSelectionAction) -> Set<String> {
        guard action == .serveFromCloud else { return Set(plan.steps.map(\.id)) }
        return plan.steps.count <= cloud.room ? Set(plan.steps.map(\.id)) : []
    }

    private var chosen: [DomainStep] { plan.steps.filter { picks.contains($0.id) } }

    var body: some View {
        NavigationStack {
            Form {
                if run.phase == .idle {
                    review
                } else {
                    progress
                    results
                }
            }
            .navigationTitle(retry ? "Review again" : action.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if run.running {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Stop", role: .destructive) { run.stop() }.disabled(run.phase == .stopping)
                    }
                } else {
                    ToolbarItem(placement: run.phase == .finished ? .confirmationAction : .cancellationAction) {
                        Button(run.phase == .finished ? "Done" : "Cancel") { dismiss() }
                    }
                }
            }
        }
        .interactiveDismissDisabled(run.running)
        .sheet(isPresented: $run.needsReauth, onDismiss: { run.reauthDismissed() }) {
            ReauthSheet(reason: "Changing these domains needs a recent sign-in.", actionTitle: "Confirm and continue") { run.resumeAfterReauth() }
        }
        .onAppear { if asked == nil { asked = WorkspaceAsk((), message: action.title, session: env.session) } }
        .onChange(of: env.session.currentOrgID) { run.stop() }
        // Reported again when the read after the run confirms more; removing a name twice is harmless.
        .onChange(of: run.phase == .finished ? run.succeeded : []) { _, done in
            guard run.phase == .finished, !done.isEmpty else { return }
            finished(done.subtracting(carried))
        }
        .storeWorkspaceBound()
    }

    // MARK: Review

    private var askedIsCurrent: Bool { asked?.current(env.session) ?? false }

    private var confirmIssue: String? {
        if !env.session.canAct(.manageEmails) { return "Your role cannot change sending domains in this workspace." }
        if !askedIsCurrent { return WorkspaceAsk<Void>.outdated }
        if chosen.isEmpty { return action == .serveFromCloud ? "Pick at least one redirect to move." : nil }
        if action == .serveFromCloud {
            if !cloud.choosable || !cloud.canServe { return cloud.cloudHint(current: "instance") }
            if chosen.count > cloud.room { return "Warmbly Cloud has room for \(cloud.room) more. Pick no more than that." }
        }
        return nil
    }

    @ViewBuilder private var review: some View {
        Section {
            if plan.steps.isEmpty {
                Text(action == .check ? "Nothing on these domains is waiting for DNS." : "None of these domains has anything to change.")
                    .foregroundStyle(WTheme.inkSecondary)
            }
            ForEach(plan.steps) { step in
                if action == .serveFromCloud {
                    Toggle(isOn: Binding(get: { picks.contains(step.id) }, set: { on in if on { picks.insert(step.id) } else { picks.remove(step.id) } })) {
                        stepLabel(step)
                    }
                } else {
                    stepLabel(step)
                }
            }
        } header: {
            Text(action == .serveFromCloud ? "Pick the redirects to move" : "\(plan.domains) \(plan.domains == 1 ? "domain" : "domains")")
        } footer: {
            Text(effect)
        }
        if !plan.omitted.isEmpty {
            Section(retry ? "Left out of this retry" : "Not included") {
                ForEach(Array(plan.omitted.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.domain).font(.subheadline.weight(.medium))
                        Text(item.reason).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
        }
        if !plan.steps.isEmpty {
            Section {
                Button(role: action.destructive ? .destructive : nil) { confirm() } label: {
                    Label(confirmTitle, systemImage: action.destructive ? "exclamationmark.triangle" : "checkmark.circle")
                }
                .disabled(confirmIssue != nil || chosen.isEmpty)
                .frame(minHeight: 44)
                if let issue = confirmIssue { Text(issue).font(.subheadline).foregroundStyle(WTheme.warning) }
            } footer: {
                Text("Each domain is read again first. One that changed since this review is left as it is and shown as skipped.")
            }
        }
    }

    private func stepLabel(_ step: DomainStep) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(step.domain).font(.subheadline.weight(.medium))
            Text("\(step.label): \(step.detail)").font(.footnote).foregroundStyle(WTheme.inkSecondary)
            if action == .clearTracking { Text("\(step.mailboxes) \(step.mailboxes == 1 ? "mailbox" : "mailboxes")").font(.footnote).foregroundStyle(WTheme.inkSecondary) }
        }
        .accessibilityElement(children: .combine)
    }

    private var confirmTitle: String {
        let count = action == .serveFromCloud ? chosen.count : plan.domains
        let noun = count == 1 ? "domain" : "domains"
        switch action {
        case .check: return "Check \(count) \(noun)"
        case .clearTracking: return "Clear tracking host on \(count) \(noun)"
        case .removeRedirects: return "Remove redirect on \(count) \(noun)"
        case .serveFromCloud: return "Move \(count) to Warmbly Cloud"
        }
    }

    private var effect: String {
        switch action {
        case .check:
            return "A pending tracking host is saved again exactly as it is, which checks its CNAME, and a waiting redirect is checked. No host or website changes."
        case .clearTracking:
            return "Links and opens in new mail from these \(plan.mailboxes) mailboxes use the shared tracking host. Links already sent keep working. The CNAME records at the DNS provider are left for you to remove."
        case .removeRedirects:
            let vendor = plan.steps.filter { $0.kind == .unforward }.count
            return "Visitors who open these domains get the domain's default page again. Remove the old records at the DNS provider too."
                + (vendor > 0 ? " \(vendor) \(vendor == 1 ? "is" : "are") forwarded by the inbox vendor, which is asked to stop; a vendor that reviews changes by hand can take a while." : "")
        case .serveFromCloud:
            return "Each keeps its website and www choice. Its root records change, so it stops redirecting until you point them where the domain then lists. Nothing on your server changes. "
                + "Warmbly Cloud has room for \(cloud.room) more; this uses \(chosen.count)."
        }
    }

    private func confirm() {
        guard confirmIssue == nil, let asked, asked.current(env.session) else { return }
        let api = env.api
        let preflight: DomainSelectionRun.Preflight?
        if action == .serveFromCloud {
            // Runs before the first send and again after a sign-in, against only what is still queued.
            let cloudCheck: DomainSelectionRun.Preflight = { (ready: [DomainStep]) async -> String? in
                let fresh = await RedirectCloud.load(api)
                guard fresh.choosable, fresh.canServe else { return "Warmbly Cloud cannot take more redirects for this instance now, so nothing was moved." }
                if ready.count > fresh.room {
                    return "Warmbly Cloud has room for \(fresh.room) more now, fewer than the \(ready.count) picked, so nothing was moved. Review again with fewer."
                }
                return nil
            }
            preflight = cloudCheck
        } else {
            preflight = nil
        }
        let next = DomainSelectionRun()
        run = next
        retryIssue = nil
        next.start(chosen, limit: action.limit, confirmedAccess: asked.access, session: env.session, api: api, preflight: preflight)
    }

    // MARK: Progress and results

    @ViewBuilder private var progress: some View {
        Section {
            if run.running {
                ProgressView(value: Double(run.finishedCount), total: Double(max(run.steps.count, 1))) {
                    Text(run.phase == .revalidating ? "Reading the domains again…" : run.phase == .stopping ? "Stopping after the changes in flight…"
                         : run.phase == .paused ? "Waiting for a recent sign-in" : "\(run.finishedCount) of \(run.steps.count)")
                }
                Button("Stop", systemImage: "stop.circle", role: .destructive) { run.stop() }
                    .disabled(run.phase == .stopping).frame(minHeight: 44)
            } else if let reason = run.stopReason {
                Text(reason).font(.subheadline).foregroundStyle(WTheme.warning)
            }
            ForEach(tally, id: \.0) { LabeledContent($0.0, value: "\($0.1)") }
        } header: {
            Text(run.running ? "Working" : "Finished")
        }
    }

    private var tally: [(String, Int)] {
        var done = 0, refused = 0, unknown = 0, missing = 0, skipped = 0, notSent = 0
        for step in run.steps {
            switch run.outcome(step).state {
            case .done: done += 1
            case .refused: refused += 1
            case .unknown: unknown += 1
            case .missing: missing += 1
            case .skipped: skipped += 1
            case .notSent: notSent += 1
            case .waiting, .sending: break
            }
        }
        let rows: [(String, Int)] = [("Done", done), ("Refused", refused), ("Not confirmed", unknown), ("Nothing found to change", missing),
                                     ("Skipped, changed since review", skipped), ("Not sent", notSent)]
        return rows.filter { $0.1 > 0 }
    }

    @ViewBuilder private var results: some View {
        Section("Domains") {
            ForEach(run.steps) { step in
                let outcome = run.outcome(step)
                NavigationLink { SendingDomainDetail(domain: step.domain) } label: {
                    WorkspaceRow(step.domain, [step.label + ": " + Self.stateLabel(outcome.state), outcome.message].filter { !$0.isEmpty }.joined(separator: " · "),
                                 symbol: Self.symbol(outcome.state), color: Self.color(outcome.state))
                }
            }
        }
        if run.phase == .finished {
            let unconfirmed = run.steps.filter { $0.destructive && run.outcome($0).state == .unknown }.count
            let again = run.retrySteps(includeUnconfirmed: includeUnconfirmed)
            Section {
                if unconfirmed > 0 { Toggle("Include \(unconfirmed) not confirmed", isOn: $includeUnconfirmed) }
                if !again.isEmpty {
                    Button("Review again for \(again.count) \(again.count == 1 ? "step" : "steps")", systemImage: "arrow.clockwise") { reviewAgain(again) }
                        .disabled(run.latest == nil || run.rereading || retryBusy).frame(minHeight: 44)
                }
                Button("Read the domains again", systemImage: "arrow.triangle.2.circlepath") { Task { await run.reread() } }
                    .disabled(run.rereading).frame(minHeight: 44)
                if run.rereading { ProgressView("Reading the domains again…") }
                if let issue = run.rereadIssue ?? retryIssue { Text(issue).font(.subheadline).foregroundStyle(WTheme.warning) }
            } footer: {
                Text(unconfirmed > 0
                     ? "Not confirmed means no answer arrived, so the change may already be in place. Open those domains before repeating them. Nothing that went through is sent again."
                     : "A retry covers only the steps that did not go through, checked against the domains as they are now. Nothing that went through is sent again.")
            }
        }
    }

    /// A retry reviews only the given steps again, each against its fresh row and never as a different change.
    private func reviewAgain(_ again: [DomainStep]) {
        let previous = run
        retryBusy = true
        retryIssue = nil
        Task {
            defer { retryBusy = false }
            let problem = await previous.retryProblem()
            guard !Task.isCancelled, run === previous else { return }
            if let problem {
                retryIssue = problem
                return
            }
            guard let latest = previous.latest, previous.phase == .finished, asked?.current(env.session) ?? false else {
                retryIssue = WorkspaceAsk<Void>.outdated
                return
            }
            let index = DomainStep.index(latest)
            var next = DomainActionPlan()
            for step in again {
                let lookup = index[step.key] ?? .absent
                if let reason = step.skipReason(lookup) {
                    next.omitted.append((step.domain, "\(step.label): \(reason)"))
                } else if case .row(let row) = lookup, let fresh = DomainStep.make(step.kind, row), fresh.reviewed == step.reviewed {
                    next.steps.append(fresh)
                } else {
                    next.omitted.append((step.domain, "\(step.label): it no longer applies to this domain."))
                }
            }
            // Anything from the last run that is not done and not retried keeps its domain selected.
            let retried = Set(next.steps.map(\.id))
            carried.formUnion(previous.steps.filter { previous.outcome($0).state != .done && !retried.contains($0.id) }.map { $0.domain.lowercased() })
            plan = next
            picks = Self.defaultPicks(next, cloud: cloud, action: action)
            includeUnconfirmed = false
            retry = true
            asked = WorkspaceAsk((), message: action.title, session: env.session)
            run = DomainSelectionRun()
        }
    }

    static func stateLabel(_ state: DomainStepOutcome.State) -> String {
        switch state {
        case .waiting: "Waiting"
        case .sending: "Sending"
        case .done: "Done"
        case .refused: "Refused"
        case .unknown: "Not confirmed"
        case .missing: "Nothing found"
        case .skipped: "Skipped"
        case .notSent: "Not sent"
        }
    }

    static func symbol(_ state: DomainStepOutcome.State) -> String {
        switch state {
        case .waiting: "circle.dashed"
        case .sending: "arrow.triangle.2.circlepath"
        case .done: "checkmark.circle"
        case .refused: "xmark.octagon"
        case .unknown: "questionmark.circle"
        case .missing: "magnifyingglass"
        case .skipped: "arrow.uturn.forward.circle"
        case .notSent: "minus.circle"
        }
    }

    static func color(_ state: DomainStepOutcome.State) -> Color {
        switch state {
        case .done: WTheme.positive
        case .refused, .unknown, .missing: WTheme.warning
        default: WTheme.inkSecondary
        }
    }
}

// MARK: - Records and CSV

enum DomainRecords {
    struct Line {
        var domain: String
        var type: String
        var name: String
        var value: String
    }

    /// Hosts waiting for their CNAME, and the records unverified redirects and websites still lack.
    static func pending(_ rows: [WorkspaceDocument]) -> (hosts: [(domain: String, host: String)], other: [Line]) {
        var hosts: [(domain: String, host: String)] = []
        var other: [Line] = []
        for row in rows {
            let domain = row.text("domain")
            for host in row.rows("tracking_domains") where !host.flag("verified") && !host.text("host").isEmpty {
                hosts.append((domain, host.text("host")))
            }
            let redirect = row.object("redirect")
            guard !redirect.isEmpty, !redirect.flag("verified") || !redirect.object("website").flag("verified") else { continue }
            if !redirect.flag("verified") {
                for record in redirect.rows("records") where record["ok"] != .bool(true) && !record.text("value").isEmpty {
                    other.append(Line(domain: domain, type: record.text("type"), name: record.text("name"), value: record.text("value")))
                }
            }
            let website = redirect.object("website")
            let proof = website.object("record")
            if !proof.isEmpty && !website.flag("verified") && !proof.text("value").isEmpty {
                other.append(Line(domain: domain, type: proof.text("type", "TXT"), name: proof.text("name"), value: proof.text("value")))
            }
        }
        return (hosts, other)
    }

    static func text(_ lines: [Line]) -> String {
        ([["Domain", "Type", "Name", "Value"]] + lines.map { [$0.domain, $0.type, $0.name, $0.value] })
            .map { $0.joined(separator: "\t") }.joined(separator: "\n")
    }
}

/// The selected domains as the dashboard exports them, with spreadsheet formulas neutralized.
enum DomainCSV {
    static let head = ["domain", "mailboxes", "authentication", "spf", "dkim", "dmarc", "tracking_host", "tracking_verified",
                       "redirect_to", "redirect_status", "vendor"]

    static func build(_ rows: [WorkspaceDocument]) -> Data {
        let lines = rows.map { row -> String in
            let hosts = row.rows("tracking_domains")
            let vendor = row.object("vendor_domain").text("vendor")
            return [
                row.text("domain"), "\(row.int("mailboxes"))", row.text("auth_state"),
                bool(row.flag("auth_spf")), bool(row.flag("auth_dkim")), bool(row.flag("auth_dmarc")),
                hosts.map { $0.text("host") }.joined(separator: " "),
                hosts.isEmpty ? "" : bool(hosts.allSatisfy { $0.flag("verified") }),
                row.object("redirect").text("target_url", row.object("vendor_domain").text("forwarding")),
                SendingDomain.redirectState(row),
                vendor.isEmpty ? "" : vendor.workspaceLabel,
            ].map(cell).joined(separator: ",")
        }
        return Data(([head.joined(separator: ",")] + lines).joined(separator: "\n").appending("\n").utf8)
    }

    private static func bool(_ value: Bool) -> String { value ? "true" : "false" }

    static func cell(_ raw: String) -> String {
        var value = raw
        // Leading characters a spreadsheet runs as a formula, including after spaces.
        if let first = value.drop(while: { $0 == " " }).first, "=+-@\t\r".contains(first) { value = "'" + value }
        return value.contains(where: { ",\"\n\r'".contains($0) }) ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
    }

    /// Writes the CSV to its own protected temporary folder; the caller removes the folder once the exporter is done.
    static func write(_ rows: [WorkspaceDocument]) throws -> URL {
        let folder = try ExportScratch.makeFolder(.domains)
        let day = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate])
        let url = folder.appendingPathComponent("sending-domains-\(day).csv")
        do {
            try build(rows).write(to: url, options: [.withoutOverwriting, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return url
    }
}

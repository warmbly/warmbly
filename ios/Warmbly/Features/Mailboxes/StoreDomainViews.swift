import SwiftUI

/// A connected domain whose DNS Warmbly does not manage, and the change that lets it take mailboxes (web `recordsByHand`).
enum StoreDNS {
    static func byHand(_ domain: WorkspaceDocument) -> Bool {
        let link = domain.object("connection")
        guard domain.text("source") == "connected" else { return false }
        return link.text("method") == "manual" || (link.text("method") == "subdomain" && !link.object("records_check").isEmpty)
    }

    /// A subdomain's last records check can predate its parent's move, so a managed parent settles it.
    static func byHand(_ domain: WorkspaceDocument, parent: WorkspaceDocument?) -> Bool {
        guard byHand(domain) else { return false }
        guard domain.object("connection").text("method") == "subdomain", let parent else { return true }
        return parent.text("source") == "connected" && (parent.object("connection").text("status") != "active" || byHand(parent))
    }

    static func inCloudflare(_ domain: WorkspaceDocument) -> Bool {
        domain.object("connection").object("dns_provider").text("connect") == "cloudflare"
    }

    static func nextStep(_ domain: WorkspaceDocument) -> String { inCloudflare(domain) ? "Connect Cloudflare" : "Change nameservers" }
}

// MARK: - List

/// The workspace's bought and connected domains.
struct StoreDomainsView: View {
    var body: some View {
        WorkspaceScreen("Domains", WorkspaceQuery("store/domains", query: ["limit": "100"])) { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No domains yet. A domain you already own can be connected under Your own domains.") { domain in
                    NavigationLink {
                        StoreDomainDetailView(id: domain.recordID, name: domain.text("name"))
                    } label: {
                        StoreDomainRow(domain: domain, parent: page.rows.first { $0.text("name") == domain.text("parent_domain") })
                    }
                }
            } footer: {
                Text("Renewals and auto-renew are read only in the app.")
            }
        }
        .storeWorkspaceBound()
    }
}

private struct StoreDomainRow: View {
    let domain: WorkspaceDocument
    let parent: WorkspaceDocument?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(domain.text("name")).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                Spacer()
                StoreBadge(domain.text("status"))
            }
            Text(summary).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            if StoreDNS.byHand(domain, parent: parent) {
                Text("\(StoreDNS.nextStep(parent ?? domain)) to add mailboxes").font(.subheadline).foregroundStyle(WTheme.warning)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var summary: String {
        var parts = [domain.text("source") == "connected" ? "Connected" : "Purchased",
                     StoreText.plural(domain.int("mailbox_count"), "mailbox", "mailboxes")]
        if !domain.text("expires_at").isEmpty { parts.append("Expires \(StoreText.day(domain.text("expires_at")))") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Detail

struct StoreDomainDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let id: String
    let name: String

    @State private var editingRecord: DNSRecordDraft?
    @State private var dnsCheck: WorkspaceDocument?
    @State private var changingConnection: StoreConnectionTarget?
    @State private var consent: StoreConsentLink?
    @State private var editingForwarding = false
    @State private var consentDone = false
    /// The domain a subdomain's records live in, whose DNS decides whether mailboxes can be added.
    @State private var parent: WorkspaceDocument?
    @State private var parentFailed = false

    var body: some View {
        let access = StoreAccess(env.session)
        WorkspaceScreen(name, WorkspaceQuery("store/domains/\(id)")) { page, _ in
            let domain = page.root
            let byHand = StoreDNS.byHand(domain, parent: parent)
            if byHand { dnsChange(domain, access) }
            overview(domain)
            forwarding(domain, access)
            mailAuth(domain)
            connection(domain, access, byHand: byHand)
            if !byHand { records(domain, access) }
            conflicts(domain, access)
            ownership(domain)
            if domain.text("provider") == "microsoft", access.manage {
                Section {
                    if consentDone {
                        StoreNotice(text: "Microsoft 365 already approved Warmbly for this domain.", symbol: "checkmark.seal", color: WTheme.positive)
                    } else {
                        WorkspaceButton("Microsoft 365 approval", symbol: "checkmark.shield") {
                            // A link started for one member, workspace or role never opens after a change.
                            let asked = StoreFlowScope.key(env.session)
                            let link = try await StoreConsentLink.start(env.api, domainID: id, domain: domain.text("name", name))
                            guard !asked.isEmpty, StoreFlowScope.key(env.session) == asked else { throw StoreFlowScope.changed }
                            if let link { consent = link } else { consentDone = true }
                        }
                    }
                } footer: {
                    Text("The domain's Microsoft 365 administrator approves Warmbly once, then its mailboxes connect. Nothing changes until they do.")
                }
            }
            if access.manage, domain.text("source") == "connected", domain.int("mailbox_count") == 0 {
                Section {
                    WorkspaceButton("Remove domain", symbol: "trash", destructive: true,
                                    confirmation: "Remove \(domain.text("name")) from Warmbly? Its records stay at your DNS host.") {
                        _ = try await env.api.change(.delete, "store/domains/\(id)")
                        dismiss()
                    }
                } footer: {
                    Text("Only a connected domain with no mailboxes can be removed. A purchased domain stays yours until it expires.")
                }
            }
        }
        .sheet(item: $editingRecord) { draft in
            NavigationStack { DNSRecordEditor(domainID: id, draft: draft) }
        }
        .sheet(isPresented: $editingForwarding) {
            NavigationStack { StoreForwardingEditor(domainID: id) }
        }
        .sheet(isPresented: Binding(get: { dnsCheck != nil }, set: { if !$0 { dnsCheck = nil } })) {
            if let dnsCheck { NavigationStack { DNSCheckResultView(result: dnsCheck) } }
        }
        .sheet(item: $changingConnection) { target in
            NavigationStack { StoreConnectionChangeView(target: target) }
        }
        .sheet(item: $consent) { link in
            NavigationStack { StoreConsentSheet(link: link) }
        }
        .storeWorkspaceBound()
    }

    @ViewBuilder private func overview(_ domain: WorkspaceDocument) -> some View {
        Section {
            LabeledContent("Status") { StoreBadge(domain.text("status")) }
            LabeledContent("Kind", value: domain.text("source") == "connected" ? "Connected, registered elsewhere" : "Bought in Warmbly")
            if !domain.text("provider").isEmpty { LabeledContent("Mailboxes on", value: StoreText.provider(domain.text("provider"))) }
            LabeledContent("Mailboxes", value: domain.int("mailbox_count").formatted())
            if !domain.text("parent_domain").isEmpty {
                LabeledContent("Records live in", value: domain.text("parent_domain"))
                    .task(id: domain.text("parent_domain")) { await loadParent(domain.text("parent_domain")) }
                if parentFailed {
                    WorkspaceButton("Couldn't read \(domain.text("parent_domain")). Try again", symbol: "arrow.clockwise") {
                        await loadParent(domain.text("parent_domain"))
                    }
                }
            }
            if !domain.text("tracking_host").isEmpty { StoreCopyRow(label: "Tracking host", value: domain.text("tracking_host")) }
            if domain.flag("renewable") {
                if !domain.text("expires_at").isEmpty { LabeledContent("Expires", value: StoreText.day(domain.text("expires_at"))) }
                LabeledContent("Auto-renew", value: domain.flag("auto_renew") ? "On" : "Off")
                if domain.int("renew_micros") > 0 {
                    LabeledContent("Renews at", value: StoreText.money(domain.int("renew_micros")) + " a year")
                }
            }
        } footer: {
            if domain.flag("renewable") { Text("Renewing, auto-renew and transfers are read only in the app.") }
        }
    }

    @ViewBuilder private func forwarding(_ domain: WorkspaceDocument, _ access: StoreAccess) -> some View {
        Section {
            LabeledContent("Forwards to", value: domain.text("forwarding_url", "Nowhere"))
            if !domain.text("forwarding_status").isEmpty, domain.text("forwarding_status") != "none" {
                LabeledContent("Forwarding") { StoreBadge(domain.text("forwarding_status")) }
            }
            if access.manage {
                Button("Change where it forwards", systemImage: "arrow.turn.up.right") { editingForwarding = true }
                    .frame(minHeight: 44)
            }
        } header: {
            Text("Website forwarding")
        } footer: {
            Text("Someone who types the domain into a browser lands on this address.")
        }
    }

    @ViewBuilder private func mailAuth(_ domain: WorkspaceDocument) -> some View {
        let auth = domain.object("mail_auth")
        if !auth.isEmpty {
            Section {
                ForEach(["mx", "spf", "dkim", "dmarc"], id: \.self) { key in
                    if !auth.text(key).isEmpty {
                        LabeledContent(key.uppercased()) { StoreBadge(auth.text(key)) }
                    }
                }
                WorkspaceButton("Check records now", symbol: "checkmark.circle") {
                    let value = try await env.api.change(.post, "store/domains/\(id)/dns/check")
                    dnsCheck = value.record
                }
            } header: {
                Text("Mail authentication")
            }
        }
    }

    private func loadParent(_ name: String) async {
        guard !name.isEmpty else { return parent = nil }
        let list = try? await WorkspaceQuery("store/domains", query: ["limit": "100"]).fetchEvery(env.api, maxPages: 100)
        let found = list?.rows.first { $0.text("name") == name }
        // A list cut short can't say the parent is missing.
        guard found != nil || list?.complete == true else {
            if !Task.isCancelled { parentFailed = true }
            return
        }
        parentFailed = false
        parent = found
    }

    /// The one way forward for a domain connected earlier with records added by its owner.
    @ViewBuilder private func dnsChange(_ domain: WorkspaceDocument, _ access: StoreAccess) -> some View {
        let name = domain.text("name", self.name)
        if domain.object("connection").text("method") == "subdomain" {
            let host = domain.text("parent_domain")
            Section {
                if let parent {
                    NavigationLink { StoreDomainDetailView(id: parent.recordID, name: host) } label: {
                        Label("Open \(host)", systemImage: "globe")
                    }
                }
            } header: {
                Text("Waiting for \(host)")
            } footer: {
                Text("\(name) uses the DNS of \(host). Its mailboxes are set up once Warmbly manages \(host).")
            }
        } else {
            let cloudflare = StoreDNS.inCloudflare(domain)
            Section {
                if access.manage {
                    Button(StoreDNS.nextStep(domain), systemImage: cloudflare ? "cloud" : "arrow.left.arrow.right") {
                        changingConnection = StoreConnectionTarget(domainID: id, domain: name, method: "manual", suggested: cloudflare ? "cloudflare" : "nameservers")
                    }
                    .frame(minHeight: 44)
                }
            } header: {
                Text("Needs a DNS change")
            } footer: {
                Text(cloudflare
                     ? "The DNS for \(name) is in Cloudflare. Its mailboxes need the account connected: Warmbly then writes every record there itself. Nothing else in the zone changes."
                     : "Mailboxes need Warmbly to manage this domain's DNS. The records it serves today are copied over, and Warmbly adds every record mail needs. You only change two nameservers at your registrar.")
            }
        }
    }

    @ViewBuilder private func connection(_ domain: WorkspaceDocument, _ access: StoreAccess, byHand: Bool) -> some View {
        let link = domain.object("connection")
        if !link.isEmpty {
            Section {
                LabeledContent("Method", value: Self.methodLabel(link.text("method")))
                LabeledContent("Status") { StoreBadge(link.text("status")) }
                if !byHand, !link.text("expires_at").isEmpty, link.text("status") == "pending" {
                    LabeledContent("Waiting until", value: StoreText.moment(link.text("expires_at")))
                }
                if !link.text("checked_at").isEmpty { LabeledContent("Last checked", value: StoreText.moment(link.text("checked_at"))) }
                let provider = link.object("dns_provider")
                if !provider.text("name").isEmpty {
                    LabeledContent("DNS host", value: provider.text("name"))
                }
                if link.text("method") == "nameservers", link.text("status") != "active" {
                    ForEach(Array(domain.strings("nameservers").enumerated()), id: \.offset) { index, server in
                        StoreCopyRow(label: "Nameserver \(index + 1)", value: server)
                    }
                    let current = link.strings("current_nameservers")
                    if !current.isEmpty {
                        LabeledContent("Public DNS shows", value: current.joined(separator: ", "))
                    }
                }
                if access.manage, !byHand {
                    WorkspaceButton("Check the connection", symbol: "arrow.clockwise") {
                        _ = try await env.api.change(.post, "store/domains/\(id)/connection/check")
                    }
                    if link.text("status") == "expired" {
                        WorkspaceButton("Start the connection again", symbol: "arrow.counterclockwise",
                                        confirmation: "Start connecting \(domain.text("name")) again? It gets a fresh 48 hours.") {
                            _ = try await env.api.change(.post, "store/domains/\(id)/connection/regenerate")
                        }
                    }
                    if ["nameservers", "cloudflare"].contains(link.text("method")) {
                        Button("Change how it's connected", systemImage: "arrow.left.arrow.right") {
                            changingConnection = StoreConnectionTarget(domainID: id, domain: domain.text("name", name), method: link.text("method"))
                        }
                            .frame(minHeight: 44)
                    }
                }
            } header: {
                Text("Connection")
            } footer: {
                if !byHand { Text(Self.connectionFooter(link)) }
            }
        }
    }

    @ViewBuilder private func records(_ domain: WorkspaceDocument, _ access: StoreAccess) -> some View {
        if case .array? = domain["dns"] {
            let rows = domain.rows("dns")
            Section {
                WorkspaceRows(rows, empty: "No records yet.") { record in
                    DNSRecordRow(record: record, editable: access.manage && !record.flag("managed")) {
                        editingRecord = DNSRecordDraft(record: record)
                    } remove: {
                        _ = try await env.api.change(.delete, "store/domains/\(id)/dns/\(record.recordID)")
                    }
                }
                if access.manage {
                    Button("Add a record", systemImage: "plus") { editingRecord = DNSRecordDraft(record: nil) }
                        .frame(minHeight: 44)
                }
            } header: {
                Text("DNS records")
            } footer: {
                Text("Locked records keep mail, tracking and forwarding working, so Warmbly manages them.")
            }
        }
    }

    @ViewBuilder private func conflicts(_ domain: WorkspaceDocument, _ access: StoreAccess) -> some View {
        let rows = domain.rows("dns_conflicts")
        if !rows.isEmpty {
            Section {
                ForEach(WorkspaceKeyedRow.key(rows)) { item in
                    let record = item.row
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(record.text("type")) \(record.text("name"))").font(.callout.monospaced()).foregroundStyle(WTheme.ink)
                        Text(record.text("content")).font(.caption.monospaced()).foregroundStyle(WTheme.inkSecondary).textSelection(.enabled)
                        if access.manage, !record.text("record_id").isEmpty {
                            WorkspaceButton("Remove this record", symbol: "trash", destructive: true,
                                            confirmation: "Remove the \(record.text("type")) record \(record.text("name"))?") {
                                _ = try await env.api.change(.delete, "store/domains/\(id)/dns/\(record.text("record_id"))")
                            }
                        } else if record.text("record_id").isEmpty {
                            Text("Remove it at your DNS host.").font(.caption).foregroundStyle(WTheme.warning)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Records blocking mail")
            }
        }
    }

    @ViewBuilder private func ownership(_ domain: WorkspaceDocument) -> some View {
        let verification = domain.object("owner_verification")
        let transfer = domain.object("transfer")
        if !verification.isEmpty || !transfer.isEmpty {
            Section("Registration") {
                if !verification.isEmpty {
                    LabeledContent("Owner email check") { StoreBadge(verification.text("status")) }
                    if !verification.text("email").isEmpty { LabeledContent("Sent to", value: verification.text("email")) }
                    if verification.text("status") != "verified", !verification.text("deadline").isEmpty {
                        LabeledContent("Confirm by", value: StoreText.day(verification.text("deadline")))
                    }
                }
                if !transfer.isEmpty {
                    LabeledContent("Transfer out") { StoreBadge(transfer.text("status")) }
                    if !transfer.text("auto_approve_at").isEmpty {
                        LabeledContent("Completes", value: StoreText.moment(transfer.text("auto_approve_at")))
                    }
                }
            }
        }
    }

    static func methodLabel(_ method: String) -> String {
        switch method {
        case "nameservers": "Nameservers point at Warmbly"
        case "cloudflare": "Through a Cloudflare account"
        case "manual": "Your own records"
        case "subdomain": "Records in the parent domain"
        default: method.workspaceLabel
        }
    }

    static func connectionFooter(_ link: WorkspaceDocument) -> String {
        switch (link.text("method"), link.text("status")) {
        case ("nameservers", "pending"):
            "First check under DNS records that the ones for your website and current mail are there, and add any that are missing. Then replace the nameservers at the registrar with these two, and turn DNSSEC off there if it is on. A pending connection expires 48 hours after it started."
        case (_, "moved"):
            "The domain's DNS moved away from Warmbly. Point it back, or change how it's connected."
        case (_, "expired"):
            "The connection wasn't finished in time. Start it again to get a new window."
        default:
            "Warmbly checks the connection on its own; check now after changing something at your DNS host."
        }
    }
}

// MARK: - Forwarding

private struct StoreForwardingEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let domainID: String
    @State private var original: String?
    @State private var url = ""
    @State private var issue: String?

    var body: some View {
        Group {
            if let original {
                WorkspaceEditor("Forwarding", valid: url.trimmedField != original && (url.trimmedField.isEmpty || valid)) {
                    _ = try await env.api.change(.patch, "store/domains/\(domainID)", ["forwarding_url": .string(url.trimmedField)])
                } content: {
                    Section {
                        TextField("https://example.com", text: $url)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    } footer: {
                        Text(url.trimmedField.isEmpty ? "Leave empty to stop forwarding." : (valid ? "" : "Use a full web address starting with https://."))
                    }
                }
            } else if let issue {
                ContentUnavailableView("Couldn't load", systemImage: "exclamationmark.triangle", description: Text(issue))
            } else {
                ProgressView()
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .storeWorkspaceBound()
        .task {
            do {
                let value: WorkspaceValue = try await env.api.get("store/domains/\(domainID)")
                let current = value.record.text("forwarding_url")
                url = current
                original = current
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    private var valid: Bool {
        guard let parsed = URL(string: url.trimmedField), let scheme = parsed.scheme?.lowercased() else { return false }
        return (scheme == "https" || scheme == "http") && parsed.host() != nil
    }
}

// MARK: - DNS records

struct DNSRecordDraft: Identifiable {
    let id = UUID()
    let record: WorkspaceDocument?
}

private struct DNSRecordRow: View {
    let record: WorkspaceDocument
    let editable: Bool
    let edit: () -> Void
    let remove: @MainActor () async throws -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: edit) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(record.text("type")).font(.caption.weight(.semibold).monospaced())
                            .foregroundStyle(WTheme.accentDeep)
                        Text(record.text("name", "@")).font(.callout.monospaced()).foregroundStyle(WTheme.ink)
                        if record.flag("managed") {
                            Image(systemName: "lock.fill").font(.caption2).foregroundStyle(WTheme.inkTertiary)
                                .accessibilityLabel("Locked")
                        }
                    }
                    Text(record.text("content")).font(.caption.monospaced()).foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(3).textSelection(.enabled)
                    let meta = [record.text("purpose").workspaceLabel,
                                record.int("priority") > 0 ? "Priority \(record.int("priority"))" : "",
                                record.int("ttl") > 0 ? "TTL \(record.int("ttl"))" : ""].filter { !$0.isEmpty }
                    if !meta.isEmpty { Text(meta.joined(separator: " · ")).font(.caption2).foregroundStyle(WTheme.inkTertiary) }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!editable)
            StoreCopyButton(label: "record value", value: record.text("content"))
            if editable {
                WorkspaceButton("Delete", symbol: "trash", destructive: true,
                                confirmation: "Delete the \(record.text("type")) record \(record.text("name", "@"))?", perform: remove)
                    .labelStyle(.iconOnly)
            }
        }
    }
}

private struct DNSRecordEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let domainID: String
    let original: WorkspaceDocument?
    @State private var type: String
    @State private var name: String
    @State private var content: String
    @State private var ttl: Int?
    @State private var priority: Int?
    /// The stored values; an unchanged field is never sent, even when it reads outside the editable range.
    private let savedTTL: PreciseIntegerState
    private let savedPriority: PreciseIntegerState
    static let ttlRange = 60...86_400
    static let priorityRange = 0...65_535

    static let types = ["A", "AAAA", "CNAME", "MX", "TXT", "SRV", "CAA"]

    init(domainID: String, draft: DNSRecordDraft) {
        self.domainID = domainID
        original = draft.record
        _type = State(initialValue: draft.record?.text("type", "A") ?? "A")
        _name = State(initialValue: draft.record?.text("name", "@") ?? "@")
        _content = State(initialValue: draft.record?.text("content") ?? "")
        savedTTL = draft.record.map { PreciseIntegerState($0["ttl"]) } ?? .unset
        savedPriority = draft.record.map { PreciseIntegerState($0["priority"]) } ?? .unset
        _ttl = State(initialValue: draft.record == nil ? 3600 : savedTTL.value)
        _priority = State(initialValue: draft.record == nil ? 10 : savedPriority.value)
    }

    private var usesPriority: Bool { type == "MX" || type == "SRV" }

    private var ttlChanged: Bool { original == nil || ttl != savedTTL.value }
    private var priorityChanged: Bool { original == nil || priority != savedPriority.value }
    private var numbersValid: Bool {
        let ttlOK = !ttlChanged || ttl.map(Self.ttlRange.contains) == true
        let priorityOK = !usesPriority || !priorityChanged || priority.map(Self.priorityRange.contains) == true
        return ttlOK && priorityOK
    }

    var body: some View {
        WorkspaceEditor(original == nil ? "Add record" : "Edit record", submit: original == nil ? "Add" : "Save",
                        valid: !name.trimmedField.isEmpty && !content.trimmedField.isEmpty && numbersValid) {
            if let original {
                var patch: WorkspaceDocument = [:]
                if name.trimmedField != original.text("name") { patch["name"] = .string(name.trimmedField) }
                if content.trimmedField != original.text("content") { patch["content"] = .string(content.trimmedField) }
                if ttlChanged, let ttl { patch["ttl"] = .integer(ttl) }
                if usesPriority, priorityChanged, let priority { patch["priority"] = .integer(priority) }
                if !patch.isEmpty { _ = try await env.api.change(.patch, "store/domains/\(domainID)/dns/\(original.recordID)", patch) }
            } else {
                var body: WorkspaceDocument = ["type": .string(type), "name": .string(name.trimmedField),
                                               "content": .string(content.trimmedField), "ttl": .integer(ttl ?? 3600)]
                if usesPriority, let priority { body["priority"] = .integer(priority) }
                _ = try await env.api.change(.post, "store/domains/\(domainID)/dns", body)
            }
        } content: {
            Section {
                if original == nil {
                    Picker("Type", selection: $type) { ForEach(Self.types, id: \.self) { Text($0).tag($0) } }
                } else {
                    LabeledContent("Type", value: type)
                }
                TextField("Name (@ for the domain itself)", text: $name)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Value", text: $content, axis: .vertical)
                    .lineLimit(1...6).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.callout.monospaced())
            }
            Section {
                PreciseIntegerField(title: "TTL", state: ttlChanged ? PreciseIntegerState(ttl) : savedTTL, range: Self.ttlRange, unit: "seconds",
                                    format: PreciseInteger.duration, unsetLabel: "Provider default", steps: [1, 60, 3600],
                                    shortcuts: [PreciseIntegerShortcut(label: "5 minutes", value: 300), PreciseIntegerShortcut(label: "1 hour", value: 3600),
                                                PreciseIntegerShortcut(label: "1 day", value: 86_400)]) {
                    if let n = $0 { ttl = n }
                }
                if usesPriority {
                    PreciseIntegerField(title: "Priority", state: priorityChanged ? PreciseIntegerState(priority) : savedPriority,
                                        range: Self.priorityRange, steps: [1, 10]) {
                        if let n = $0 { priority = n }
                    }
                }
            } footer: {
                Text("Names are relative to the domain, so \"www\" means www.your-domain.")
            }
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .storeWorkspaceBound()
    }
}

private struct DNSCheckResultView: View {
    @Environment(\.dismiss) private var dismiss
    let result: WorkspaceDocument

    var body: some View {
        List {
            let servers = result.strings("nameservers")
            if !servers.isEmpty {
                Section("Nameservers in public DNS") {
                    ForEach(servers, id: \.self) { Text($0).font(.callout.monospaced()) }
                }
            }
            Section("Records") {
                WorkspaceRows(result.rows("records"), empty: "No records to check.") { record in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(record.text("type")) \(record.text("name", "@"))").font(.callout.monospaced())
                            Text(record.text("content")).font(.caption.monospaced()).foregroundStyle(WTheme.inkSecondary).lineLimit(2)
                        }
                        Spacer()
                        StoreBadge(record.text("status"))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .navigationTitle("DNS check")
        .storeWorkspaceBound()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
    }
}

// MARK: - Connection

/// The connected domain a connection change is for, fixed when the sheet opened.
struct StoreConnectionTarget: Identifiable, Equatable {
    let id = UUID()
    let domainID: String
    let domain: String
    let method: String
    /// The way in the domain needs, picked when the sheet opens.
    var suggested: String?
}

/// The exact free change the member is asked to confirm, with where it was asked.
private struct StoreConnectionReview: Equatable {
    let domain: String
    let method: String
    let accountID: String
    let accountName: String
    let scopeKey: String

    var body: WorkspaceDocument {
        var body: WorkspaceDocument = ["method": .string(method)]
        if method == "cloudflare" { body["cloudflare_account_id"] = .string(accountID) }
        return body
    }
}

/// Moves a connected domain between a Cloudflare account and nameservers. Nothing is charged.
private struct StoreConnectionChangeView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let target: StoreConnectionTarget
    @State private var method: String
    @State private var account: String?
    @State private var accounts: [WorkspaceDocument] = []
    @State private var review: StoreConnectionReview?
    @State private var write = StoreKeyedWrite()
    @State private var action = WorkspaceAction()
    @State private var done = false

    init(target: StoreConnectionTarget) {
        self.target = target
        _method = State(initialValue: target.suggested ?? (target.method == "cloudflare" ? "nameservers" : "cloudflare"))
    }

    /// Moving to nameservers again changes nothing; another Cloudflare account is still a change.
    private var ready: Bool {
        !done && !(method == "nameservers" && target.method == "nameservers") && (method == "nameservers" || account != nil)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Domain", value: target.domain)
                LabeledContent("Now", value: StoreDomainDetailView.methodLabel(target.method))
            }
            Section {
                Picker("Connect through", selection: $method) {
                    Text("A Cloudflare account").tag("cloudflare")
                    Text("Nameservers").tag("nameservers")
                }
                .pickerStyle(.inline)
                .labelsHidden()
                if method == "cloudflare" {
                    StoreCloudflareAccountPicker(selected: $account, accounts: $accounts)
                }
            } header: {
                Text("Change to")
            } footer: {
                Text(method == "cloudflare"
                     ? "Warmbly writes the records mail needs in that Cloudflare account's zone for \(target.domain). Nothing else in the zone changes."
                     : "The records \(target.domain) serves today are copied over, so the website and current mail keep working. You then set two nameservers at the registrar, and Warmbly hosts its DNS from then on.")
            }
            if let message = write.message {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                    if write.uncertain, !write.resendable {
                        Button("Close and check the domain", systemImage: "arrow.clockwise") { dismiss() }
                            .frame(minHeight: 44)
                    }
                }
            }
        }
        .navigationTitle("Change connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Review") { prepareReview() }
                    .disabled(!ready || action.busy || (write.uncertain && !write.resendable))
            }
        }
        .confirmationDialog("Change how \(target.domain) is connected?", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), titleVisibility: .visible, presenting: review) { asked in
            Button(asked.method == "cloudflare" ? "Use \(asked.accountName)" : "Use nameservers") { commit(asked) }
            Button("Cancel", role: .cancel) {}
        } message: { asked in
            Text(asked.method == "cloudflare"
                 ? "\(asked.domain) moves to the Cloudflare account \(asked.accountName). Warmbly writes the records mail needs there. Nothing is charged."
                 : "\(asked.domain) moves to Warmbly's nameservers. Mail and the website keep working while you change two nameservers at the registrar. Nothing is charged.")
        }
        .onChange(of: method) { review = nil }
        .onChange(of: account) { review = nil }
        .onChange(of: StoreFlowScope.key(env.session)) { review = nil; write.reset() }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .storeWorkspaceBound()
    }

    /// Checks the account is still connected and usable, then shows exactly what will be sent.
    private func prepareReview() {
        guard ready, review == nil else { return }
        let method = self.method, account = self.account ?? ""
        action.run({
            guard let scope = await StoreFlowScope.current(env) else { throw StoreFlowScope.changed }
            var name = ""
            if method == "cloudflare" {
                guard let row = try await StoreCloudflareAccountPicker.verify(account, env: env, scope: scope) else {
                    self.account = nil
                    throw WorkspaceIssue("That Cloudflare account is no longer connected. Pick another one or connect it again.")
                }
                name = row.text("account_name", "Cloudflare account")
            }
            guard method == self.method, method == "nameservers" || account == self.account else { return }
            review = StoreConnectionReview(domain: target.domain, method: method, accountID: account, accountName: name,
                                           scopeKey: StoreFlowScope.key(env.session))
        }, in: env.session.currentOrgID, announce: false)
    }

    private func commit(_ asked: StoreConnectionReview) {
        review = nil
        guard !done, asked.scopeKey == StoreFlowScope.key(env.session), !asked.scopeKey.isEmpty,
              asked.method == method, asked.method == "nameservers" || asked.accountID == account else {
            action.error = "The details or your access changed after you were asked, so nothing was changed. Review it again."
            return
        }
        action.run({
            // Checked again here, also when a fresh sign-in runs it a second time.
            guard !done else { return }
            guard let scope = await StoreFlowScope.current(env), StoreFlowScope.key(env.session) == asked.scopeKey else { throw StoreFlowScope.changed }
            if asked.method == "cloudflare" {
                guard try await StoreCloudflareAccountPicker.verify(asked.accountID, env: env, scope: scope) != nil else {
                    throw WorkspaceIssue("That Cloudflare account is no longer connected, so nothing was changed.")
                }
            }
            _ = try await write.send(env.api, path: "store/domains/\(target.domainID)/connection", body: asked.body, scope: scope)
            done = true
            dismiss()
        }, in: env.session.currentOrgID)
    }
}

extension WorkspaceSource {
    static let cloudflareAccounts = Self(query: .init("store/cloudflare-accounts"), title: "account_name")
}

// MARK: - Connect a domain

/// What a lookup found, for the cleaned name and the access it was read under.
private struct StoreDomainLookup: Equatable {
    let query: String
    let scopeKey: String
    let document: WorkspaceDocument

    /// The name the server will connect, as it wrote it back.
    var domain: String { document.text("domain", query) }
    var existingID: String { document.text("existing_id") }
    var recommended: String { document.text("recommended_method") == "cloudflare" ? "cloudflare" : "nameservers" }
    var onCloudflare: Bool { document.object("dns_provider").text("connect") == "cloudflare" || recommended == "cloudflare" }
}

/// The exact connect the member is asked to confirm.
private struct StoreConnectReview: Equatable {
    let domain: String
    let method: String
    let accountID: String
    let accountName: String
    let scopeKey: String

    var body: WorkspaceDocument {
        var body: WorkspaceDocument = ["domain": .string(domain), "method": .string(method)]
        if method == "cloudflare" { body["cloudflare_account_id"] = .string(accountID) }
        return body
    }

    var effect: String {
        method == "cloudflare"
            ? "Warmbly adds and keeps the records mail needs in \(domain)'s zone in the Cloudflare account \(accountName), starting now. Nothing else in the zone changes. Nothing is charged."
            : "Nothing changes at your registrar yet. Warmbly shows two nameservers to set there next; once they're set, Warmbly hosts \(domain)'s DNS, including the records mail needs. Nothing is charged."
    }
}

/// Adds a domain registered elsewhere: looks up its DNS host first, then connects it. Nothing is charged.
struct StoreConnectDomainView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var domain = ""
    @State private var lookup: StoreDomainLookup?
    @State private var lookingUp = false
    @State private var lookupID = 0
    @State private var issue: String?
    /// Nil follows the lookup's recommendation; a member's pick survives a late lookup of the same name.
    @State private var method: String?
    @State private var account: String?
    @State private var accounts: [WorkspaceDocument] = []
    @State private var review: StoreConnectReview?
    @State private var write = StoreKeyedWrite()
    @State private var action = WorkspaceAction()
    @State private var refused: String?
    @State private var connected: StoreDomainRoute?

    var body: some View {
        Form {
            Section {
                TextField("example.com", text: $domain)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit(look)
                Button {
                    look()
                } label: {
                    HStack { Text("Look up"); if lookingUp { Spacer(); ProgressView() } }
                }
                .disabled(!Self.looksLikeDomain(cleanDomain) || lookingUp)
                .frame(minHeight: 44)
            } footer: {
                Text(!domain.trimmedField.isEmpty && !Self.looksLikeDomain(cleanDomain)
                     ? "Enter a domain name, like acme.com."
                     : "Warmbly checks who hosts the domain's DNS. Nothing changes yet, and nothing is charged for a domain you already own.")
            }
            if let issue {
                Section { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) }
            }
            if let lookup, lookup.query == cleanDomain { found(lookup) }
            followUp
        }
        .navigationTitle("Connect a domain")
        .storeWorkspaceBound()
        .navigationBarTitleDisplayMode(.inline)
        .workspaceAction(action)
        .confirmationDialog(review.map { "Connect \($0.domain)?" } ?? "", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), titleVisibility: .visible, presenting: review) { asked in
            Button(asked.method == "cloudflare" ? "Connect through \(asked.accountName)" : "Connect with nameservers") { commit(asked) }
            Button("Cancel", role: .cancel) {}
        } message: { asked in
            Text(asked.effect)
        }
        .onChange(of: cleanDomain) { _, now in
            // Another name: nothing chosen or refused for the last one carries over. The same name keeps it all.
            guard now != lookup?.query else { return }
            lookupID += 1
            lookingUp = false
            lookup = nil
            method = nil
            account = nil
            issue = nil
            refused = nil
            review = nil
            write.reset()
        }
        .onChange(of: method) { review = nil }
        .onChange(of: account) { review = nil }
        .onChange(of: StoreFlowScope.key(env.session)) {
            lookupID += 1
            lookingUp = false
            lookup = nil
            method = nil
            account = nil
            accounts = []
            issue = nil
            refused = nil
            review = nil
            write.reset()
        }
        .navigationDestination(item: $connected) { route in
            StoreDomainDetailView(id: route.id, name: route.name)
        }
    }

    /// What is sent: lowercase, no scheme, path, trailing dot or leading www, as the dashboard sends it.
    private var cleanDomain: String {
        var text = domain.trimmedField.lowercased()
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        if let cut = text.firstIndex(where: { "/?#".contains($0) }) { text = String(text[..<cut]) }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    static func looksLikeDomain(_ name: String) -> Bool {
        name.range(of: #"^(?=.{3,253}$)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$"#, options: .regularExpression) != nil
    }

    private func chosen(_ lookup: StoreDomainLookup) -> String {
        guard let method, method == "nameservers" || lookup.onCloudflare else { return lookup.recommended }
        return method
    }

    private func methodBinding(_ lookup: StoreDomainLookup) -> Binding<String> {
        Binding(get: { chosen(lookup) }, set: { method = $0 })
    }

    @ViewBuilder private func found(_ lookup: StoreDomainLookup) -> some View {
        let provider = lookup.document.object("dns_provider")
        Section("What Warmbly found") {
            LabeledContent("Domain", value: lookup.domain)
            LabeledContent("DNS host", value: provider.text("name", "Not recognised"))
            let servers = lookup.document.strings("nameservers")
            if !servers.isEmpty { LabeledContent("Nameservers", value: servers.joined(separator: ", ")) }
        }
        if !lookup.existingID.isEmpty {
            Section {
                NavigationLink("Open \(lookup.domain)") {
                    StoreDomainDetailView(id: lookup.existingID, name: lookup.domain)
                }
            } footer: {
                Text("This domain is already in the workspace.")
            }
        } else {
            let method = chosen(lookup)
            Section {
                Picker("Connect through", selection: methodBinding(lookup)) {
                    Text("Nameservers").tag("nameservers")
                    if lookup.onCloudflare { Text("A Cloudflare account").tag("cloudflare") }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                if method == "cloudflare" {
                    StoreCloudflareAccountPicker(selected: $account, accounts: $accounts)
                }
                Button("Review and connect \(lookup.domain)", systemImage: "link") { prepareReview(lookup) }
                    .disabled((method == "cloudflare" && account == nil) || action.busy || review != nil || (write.uncertain && !write.resendable))
                    .frame(minHeight: 44)
            } header: {
                Text("How to connect")
            } footer: {
                Text((method == "cloudflare"
                      ? "Your DNS stays in Cloudflare. Warmbly adds and keeps the records mail needs there."
                      : "Two values at your registrar. Warmbly keeps every record right from then on.")
                     + (method == lookup.recommended ? " Recommended for this domain." : ""))
            }
        }
    }

    /// After an answer that may mean the domain is already here, or no clear answer: a fresh look, never a resend.
    @ViewBuilder private var followUp: some View {
        if let note = refused ?? write.message {
            Section {
                Label(note, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.warning)
                if Self.looksLikeDomain(cleanDomain) {
                    Button("Look up \(cleanDomain) again", systemImage: "magnifyingglass") { look() }
                        .disabled(lookingUp)
                        .frame(minHeight: 44)
                }
                NavigationLink("Open your domains") { StoreDomainsView() }
            } footer: {
                Text("Looking it up shows whether it's already in the workspace. Nothing is sent again until you choose to.")
            }
        }
    }

    private func look() {
        let name = cleanDomain
        guard Self.looksLikeDomain(name), !lookingUp else { return }
        lookupID += 1
        let mine = lookupID
        lookingUp = true
        issue = nil
        Task {
            defer { if mine == lookupID { lookingUp = false } }
            guard let scope = await StoreFlowScope.current(env) else {
                if mine == lookupID { issue = StoreFlowScope.changed.localizedDescription }
                return
            }
            do {
                let value: WorkspaceValue = try await scope.run { try await env.api.get("store/domains/lookup", query: ["domain": name]) }
                // A late answer for an earlier name, member, workspace or access is dropped.
                guard mine == lookupID, name == cleanDomain, await scope.stillCurrent(env) else { return }
                let same = lookup?.query == name
                lookup = StoreDomainLookup(query: name, scopeKey: StoreFlowScope.key(env.session), document: value.record)
                if !same {
                    method = nil
                    account = nil
                }
                // This look is the member's check after an unclear or refused connect.
                refused = nil
                if write.uncertain { write.reset() }
            } catch is CancellationError {
                return
            } catch {
                guard mine == lookupID else { return }
                issue = error.localizedDescription
            }
        }
    }

    /// Checks the lookup and account are still current, then shows exactly what will be sent.
    private func prepareReview(_ lookup: StoreDomainLookup) {
        guard review == nil, lookup.query == cleanDomain, lookup.existingID.isEmpty else { return }
        let method = chosen(lookup), account = self.account ?? ""
        action.run({
            guard let scope = await StoreFlowScope.current(env), StoreFlowScope.key(env.session) == lookup.scopeKey else {
                throw WorkspaceIssue("Your workspace or access changed since the lookup. Look the domain up again.")
            }
            var name = ""
            if method == "cloudflare" {
                guard let row = try await StoreCloudflareAccountPicker.verify(account, env: env, scope: scope) else {
                    self.account = nil
                    throw WorkspaceIssue("That Cloudflare account is no longer connected. Pick another one or connect it again.")
                }
                name = row.text("account_name", "Cloudflare account")
            }
            guard self.lookup == lookup, chosen(lookup) == method, method == "nameservers" || self.account == account else { return }
            review = StoreConnectReview(domain: lookup.domain, method: method, accountID: account, accountName: name, scopeKey: lookup.scopeKey)
        }, in: env.session.currentOrgID, announce: false)
    }

    private func commit(_ asked: StoreConnectReview) {
        review = nil
        guard let lookup, lookup.domain == asked.domain, lookup.query == cleanDomain, chosen(lookup) == asked.method,
              asked.method == "nameservers" || account == asked.accountID,
              asked.scopeKey == StoreFlowScope.key(env.session), !asked.scopeKey.isEmpty else {
            action.error = "The domain, method or your access changed after you were asked, so nothing was connected. Review it again."
            return
        }
        refused = nil
        action.run({
            // Checked again here, also when a fresh sign-in runs it a second time.
            guard connected == nil else { return }
            guard let scope = await StoreFlowScope.current(env), StoreFlowScope.key(env.session) == asked.scopeKey else { throw StoreFlowScope.changed }
            if asked.method == "cloudflare" {
                guard try await StoreCloudflareAccountPicker.verify(asked.accountID, env: env, scope: scope) != nil else {
                    throw WorkspaceIssue("That Cloudflare account is no longer connected, so nothing was connected.")
                }
            }
            let created: WorkspaceDocument
            do {
                created = try await write.send(env.api, path: "store/domains/connect", body: asked.body, scope: scope).record
            } catch let failure as APIError where failure.code == "domain_unavailable" {
                // Already in this workspace, or taken by another one: a fresh lookup tells which.
                refused = failure.localizedDescription
                throw failure
            }
            guard await scope.stillCurrent(env) else { return }
            domain = ""
            if created.recordID.isEmpty {
                action.notice = "\(asked.domain) is connected. Open it from your domains."
            } else {
                connected = StoreDomainRoute(id: created.recordID, name: created.text("name", asked.domain))
            }
        }, in: env.session.currentOrgID)
    }
}

struct StoreDomainRoute: Identifiable, Hashable {
    let id: String
    let name: String
}

// MARK: - Microsoft 365 approval

/// Where a purchased domain's Microsoft 365 administrator approves Warmbly. Held only in memory, never stored.
struct StoreConsentLink: Identifiable {
    let id = UUID()
    let url: URL
    let expires: String
    /// What it was started for: shown on the sheet, and used to read the outcome back.
    var domainID = ""
    var domain = ""
    var address = ""

    var expiresAt: Date? { StoreText.parse(expires) }

    /// Nil when Microsoft 365 already approved Warmbly and nothing is left to do.
    @MainActor static func start(_ api: APIClient, domainID: String, domain: String = "", address: String = "") async throws -> StoreConsentLink? {
        let link = try await api.change(.post, "store/domains/\(domainID)/microsoft-consent").record
        if link.flag("consented") { return nil }
        guard let url = approvalURL(link.text("url")) else {
            throw WorkspaceIssue("The server didn't return a Microsoft approval link. Try again.")
        }
        let expires = link.text("expires_at")
        if let at = StoreText.parse(expires), at <= .now {
            throw WorkspaceIssue("The approval link had already expired. Try again.")
        }
        return StoreConsentLink(url: url, expires: expires, domainID: domainID,
                                domain: domain.trimmingCharacters(in: .whitespaces).lowercased(), address: address)
    }

    /// Microsoft's tenant admin-consent page with the server's single purchased-consent state, nothing else.
    static func approvalURL(_ raw: String) -> URL? {
        guard let url = StoreProviderSheet.trusted(raw, host: "login.microsoftonline.com", path: "/organizations/v2.0/adminconsent"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let states = items.filter { $0.name == "state" }
        guard states.count == 1, states[0].value?.hasPrefix("mpc_") == true else { return nil }
        return url
    }

    /// The domain part of a mailbox address, for a link started from a mailbox.
    static func domain(of address: String) -> String {
        address.split(separator: "@").last.map { String($0).lowercased() } ?? ""
    }
}

/// Runs the admin approval in the system sheet and reports Microsoft's answer and the mailboxes now; a closed or expired sheet is never approval.
struct StoreConsentSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var link: StoreConsentLink
    @State private var phase = Phase.ready
    /// Opened here once, so its single-use state may be spent; it is not opened or shared again.
    @State private var opened = false
    @State private var expired = false
    @State private var report: Report?
    @State private var check: Report?
    @State private var task: Task<Void, Never>?
    @State private var runID = 0
    @State private var scopeKey: String?
    /// Nil until known: whether the page can come back to the app on its own.
    @State private var returnsHere: Bool?

    init(link: StoreConsentLink) {
        _link = State(initialValue: link)
    }

    private enum Phase: Equatable { case ready, waiting, checking, renewing }

    private struct Report: Equatable {
        let text: String
        let symbol: String
        let color: Color
    }

    /// The dashboard page the server sends the administrator back to, with `domain` and `status`.
    private static let returnPath = "/app/emails/domains"

    private var allowed: Bool { scopeKey != nil && scopeKey == StoreFlowScope.key(env.session) && scopeKey?.isEmpty == false }

    var body: some View {
        List {
            Section {
                if !link.domain.isEmpty { LabeledContent("Domain", value: link.domain) }
                if !link.address.isEmpty { LabeledContent("Mailbox", value: link.address) }
                if expired {
                    LabeledContent("Link") { StoreBadge("expired") }
                } else if !link.expires.isEmpty {
                    LabeledContent("Link works until", value: StoreText.moment(link.expires))
                }
            } footer: {
                Text("Only the domain's Microsoft 365 administrator can approve Warmbly. Nothing changes until they do.")
            }

            Section {
                Button {
                    approve()
                } label: {
                    HStack {
                        Label("Approve as the administrator", systemImage: "person.badge.shield.checkmark")
                        if phase == .waiting || phase == .checking { Spacer(); ProgressView() }
                    }
                }
                .disabled(!allowed || expired || opened || phase != .ready)
                .frame(minHeight: 44)
                ShareLink(item: link.url) { Label("Send the link to the administrator", systemImage: "square.and.arrow.up") }
                    .disabled(!allowed || expired || opened)
                    .frame(minHeight: 44)
                if opened || expired {
                    Button {
                        renew()
                    } label: {
                        HStack { Label("Get a new link", systemImage: "arrow.counterclockwise"); if phase == .renewing { Spacer(); ProgressView() } }
                    }
                    .disabled(!allowed || phase != .ready)
                    .frame(minHeight: 44)
                }
                if opened {
                    Button("Check again", systemImage: "arrow.clockwise") { recheck() }
                        .disabled(!allowed || phase != .ready)
                        .frame(minHeight: 44)
                }
            } footer: {
                Text(footer)
            }

            if let report {
                Section("What Microsoft answered") { StoreNotice(text: report.text, symbol: report.symbol, color: report.color) }
            }
            if let check {
                Section("Mailboxes now") { StoreNotice(text: check.text, symbol: check.symbol, color: check.color) }
            }
            if scopeKey?.isEmpty == true {
                Section { StoreNotice(text: "You can't manage mailboxes in this workspace, so the approval can't be started here.", symbol: "lock") }
            }
        }
        .navigationTitle("Microsoft 365 approval")
        .storeWorkspaceBound()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        .onAppear { if scopeKey == nil { scopeKey = StoreFlowScope.key(env.session) } }
        .onChange(of: StoreFlowScope.key(env.session)) { _, now in
            guard let scopeKey, now != scopeKey else { return }
            stop()
            dismiss()
        }
        .task { returnsHere = await WorkspaceOAuth.dashboardHost() != nil }
        .task(id: link.id) {
            guard let at = link.expiresAt else { return }
            expired = at <= .now
            guard !expired else { return }
            try? await Task.sleep(for: .seconds(max(at.timeIntervalSinceNow, 1)))
            if !Task.isCancelled { expired = true }
        }
    }

    private var footer: String {
        var parts = ["Send it only to the domain's Microsoft 365 administrator. It works once, until the time above."]
        if returnsHere == false { parts.append(StoreProviderSheet.selfHostClose) }
        if opened { parts.append("This link was opened here, so it isn't opened or shared again. Get a new one if the approval didn't finish.") }
        return parts.joined(separator: " ")
    }

    private func stop() {
        task?.cancel()
        task = nil
        runID += 1
        if phase != .ready { phase = .ready }
    }

    private func approve() {
        guard allowed, phase == .ready, !expired, !opened else { return }
        let link = self.link
        runID += 1
        let mine = runID
        phase = .waiting
        report = nil
        task = Task {
            guard let scope = await StoreFlowScope.current(env), StoreFlowScope.key(env.session) == scopeKey else {
                return end(mine, StoreFlowScope.changed.localizedDescription)
            }
            let host = await WorkspaceOAuth.dashboardHost()
            guard mine == runID, await scope.stillCurrent(env) else { return }
            let ending: StoreProviderSheet.Ending
            do {
                ending = try await StoreProviderSheet.present(link.url, returnHost: host, path: Self.returnPath, until: link.expiresAt)
            } catch is CancellationError {
                return
            } catch {
                return end(mine, error.localizedDescription)
            }
            // A return for a closed sheet, another member or another workspace changes nothing on screen.
            guard mine == runID, !Task.isCancelled, await scope.stillCurrent(env) else { return }
            opened = true
            let answer = Self.answer(ending, host: host, link: link)
            if ending == .expired { expired = true }
            report = answer
            phase = .checking
            let now = await Self.readBack(link, env: env, scope: scope)
            guard mine == runID, !Task.isCancelled, await scope.stillCurrent(env) else { return }
            check = now
            phase = .ready
            NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
        }
    }

    private func end(_ mine: Int, _ message: String) {
        guard mine == runID else { return }
        report = Report(text: message, symbol: "exclamationmark.triangle", color: WTheme.negative)
        phase = .ready
    }

    /// Reads the mailboxes again; nothing is sent to Microsoft or started again.
    private func recheck() {
        guard allowed, phase == .ready else { return }
        let link = self.link
        runID += 1
        let mine = runID
        phase = .checking
        task = Task {
            guard let scope = await StoreFlowScope.current(env), StoreFlowScope.key(env.session) == scopeKey else {
                return end(mine, StoreFlowScope.changed.localizedDescription)
            }
            let now = await Self.readBack(link, env: env, scope: scope)
            guard mine == runID, !Task.isCancelled, await scope.stillCurrent(env) else { return }
            check = now
            phase = .ready
        }
    }

    /// A new link for the same domain, chosen by the member; an approval already in place says so instead.
    private func renew() {
        guard allowed, phase == .ready, !link.domainID.isEmpty else { return }
        let old = self.link
        runID += 1
        let mine = runID
        phase = .renewing
        task = Task {
            guard let scope = await StoreFlowScope.current(env), StoreFlowScope.key(env.session) == scopeKey else {
                return end(mine, StoreFlowScope.changed.localizedDescription)
            }
            do {
                let next = try await scope.run {
                    try await StoreConsentLink.start(env.api, domainID: old.domainID, domain: old.domain, address: old.address)
                }
                guard mine == runID, !Task.isCancelled, await scope.stillCurrent(env) else { return }
                if let next {
                    link = next
                    opened = false
                    expired = false
                    report = nil
                    check = nil
                } else {
                    report = Report(text: "Microsoft 365 already approved Warmbly\(old.domain.isEmpty ? "" : " for \(old.domain)"). Its mailboxes connect on their own.",
                                    symbol: "checkmark.seal", color: WTheme.positive)
                }
                phase = .ready
            } catch is CancellationError {
                return
            } catch {
                end(mine, error.localizedDescription)
            }
        }
    }

    /// What the page's ending says, read only from a return on the expected page for this domain.
    private static func answer(_ ending: StoreProviderSheet.Ending, host: String?, link: StoreConsentLink) -> Report {
        switch ending {
        case .expired:
            return Report(text: "The link expired before the approval came back. Nothing is marked approved. Get a new link to try again.",
                          symbol: "clock.badge.exclamationmark", color: WTheme.warning)
        case .closed:
            return Report(text: "The page was closed before it came back here, so the app can't tell how it ended. It may still have finished; the mailboxes below show what's visible now.",
                          symbol: "questionmark.circle", color: WTheme.inkSecondary)
        case let .returned(back):
            // Only the exact page the server sends back, naming this domain once, is read.
            guard let host,
                  let fields = StoreProviderSheet.returnFields(back, host: host, path: returnPath, keys: ["domain", "status"]),
                  let returned = fields["domain"]?.lowercased(), !returned.isEmpty, fields["status"] != nil,
                  link.domain.isEmpty || returned == link.domain else {
                return Report(text: "The page came back for something else, so nothing is read from it. The mailboxes below show where it stands.",
                              symbol: "exclamationmark.triangle", color: WTheme.warning)
            }
            let name = link.domain.isEmpty ? "the domain" : link.domain
            switch fields["status"] {
            case "connected":
                return Report(text: "Microsoft confirmed the administrator approved Warmbly for \(name). Its mailboxes connect on their own.",
                              symbol: "checkmark.seal", color: WTheme.positive)
            case "cancelled":
                return Report(text: "The administrator declined or stopped the approval. Nothing changed.",
                              symbol: "xmark.circle", color: WTheme.warning)
            case "error":
                return Report(text: "The approval didn't finish: Microsoft or the administrator's sign-in didn't confirm it for \(name). Nothing is marked approved.",
                              symbol: "exclamationmark.triangle", color: WTheme.negative)
            default:
                return Report(text: "The page came back without an answer, so nothing is read from it. The mailboxes below show where it stands.",
                              symbol: "questionmark.circle", color: WTheme.inkSecondary)
            }
        }
    }

    /// The workspace's purchased mailboxes on this domain that still wait for the administrator (a read only).
    private static func readBack(_ link: StoreConsentLink, env: AppEnvironment, scope: StoreFlowScope) async -> Report? {
        guard !link.domainID.isEmpty else { return nil }
        do {
            let read = try await scope.run { try await WorkspaceQuery("store/mailboxes", query: ["limit": "100"]).fetchEvery(env.api) }
            let mine = read.rows.filter { $0.text("domain_id") == link.domainID }
            let waiting = mine.filter { $0.text("action_required") == "microsoft_consent" }.count
            let name = link.domain.isEmpty ? "this domain" : link.domain
            if !read.complete, waiting == 0 {
                return Report(text: "Not every mailbox could be read, so the app can't tell yet whether any on \(name) still waits. Check again.",
                              symbol: "questionmark.circle", color: WTheme.inkSecondary)
            }
            if mine.isEmpty {
                return Report(text: "No purchased mailbox on \(name) is listed yet.", symbol: "tray", color: WTheme.inkSecondary)
            }
            if waiting > 0 {
                return Report(text: "\(StoreText.plural(waiting, "mailbox", "mailboxes")) on \(name) still \(waiting == 1 ? "waits" : "wait") for the administrator.",
                              symbol: "hourglass", color: WTheme.warning)
            }
            return Report(text: "No mailbox on \(name) is waiting for the administrator now. Connecting can take a few minutes.",
                          symbol: "checkmark.circle", color: WTheme.positive)
        } catch is CancellationError {
            return nil
        } catch {
            return Report(text: "Couldn't check the mailboxes: \(error.localizedDescription)", symbol: "exclamationmark.triangle", color: WTheme.negative)
        }
    }
}

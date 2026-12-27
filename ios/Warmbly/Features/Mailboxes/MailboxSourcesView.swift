import Combine
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Mailbox sources besides one login: sign-in links, client connect links, vendor accounts and import history.
struct MailboxSourcesView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var vendors: [VendorConnection]?
    @State private var imports: [WorkspaceDocument]?
    @State private var issue: String?
    @State private var connecting = false
    @State private var revision = 0
    @State private var loadedOrg: String?

    private struct VendorList: Decodable { var data: [VendorConnection] }

    var body: some View {
        Group {
            if env.session.can(.manageEmails) {
                list
            } else {
                ContentUnavailableView("Mailbox sources are for mailbox managers", systemImage: "lock",
                                       description: Text("Ask a workspace admin for the Manage mailboxes permission."))
            }
        }
        .navigationTitle("Vendors, links and imports")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var list: some View {
        List {
            if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { revision += 1 }
                }
            }

            Section {
                NavigationLink {
                    MailboxSigninLinksView()
                } label: {
                    WorkspaceRow("Sign-in links", "Send a mailbox owner a link to sign in to Google or Microsoft",
                                 symbol: "link", color: WTheme.accentDeep)
                }
                NavigationLink {
                    MailboxClientLinksView()
                } label: {
                    WorkspaceRow("Client connect links", "Let a client connect several mailboxes without an account",
                                 symbol: "person.2.badge.key", color: .indigo)
                }
            } header: {
                Text("Links")
            }

            Section {
                if let vendors {
                    if vendors.isEmpty {
                        Text("No vendor accounts yet.").foregroundStyle(WTheme.inkSecondary)
                    }
                    ForEach(vendors) { conn in
                        NavigationLink {
                            MailboxVendorConnectionView(connection: conn, onChange: { revision += 1 })
                        } label: {
                            WorkspaceRow(conn.label.isEmpty ? MailboxSourceText.vendorName(conn.vendor) : conn.label,
                                         vendorSubtitle(conn),
                                         symbol: "shippingbox",
                                         color: conn.isActive ? WTheme.positive : WTheme.negative)
                        }
                    }
                } else if issue == nil {
                    HStack { ProgressView(); Text("Loading…").foregroundStyle(WTheme.inkSecondary) }
                }
                Button {
                    connecting = true
                } label: {
                    Label("Connect a vendor account or import a file", systemImage: "plus.circle")
                }
                .frame(minHeight: 44)
            } header: {
                Text("Inbox vendors")
            } footer: {
                Text("A vendor's key stays on the server, and a linked GraphKit workspace needs none. Removing an account leaves the mailboxes it brought in here.")
            }

            Section {
                if let imports {
                    if imports.isEmpty {
                        Text("No imports yet.").foregroundStyle(WTheme.inkSecondary)
                    }
                    ForEach(WorkspaceKeyedRow.key(Array(imports.prefix(3)))) { item in
                        NavigationLink {
                            MailboxImportDetailView(importID: item.row.recordID)
                        } label: {
                            MailboxImportSummaryRow(record: item.row)
                        }
                    }
                }
                NavigationLink {
                    MailboxImportsView()
                } label: {
                    Label("All imports", systemImage: "clock.arrow.circlepath")
                }
            } header: {
                Text("Recent imports")
            }
        }
        .listStyle(.insetGrouped)
        .task(id: "\(revision)-\(env.session.currentOrgID ?? "")") { await load() }
        .refreshable { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
        .fullScreenCover(isPresented: $connecting) {
            MailboxConnectFlow(
                onClose: { connecting = false; revision += 1 },
                onConnected: { _ in revision += 1 },
                onImported: { revision += 1 }
            )
        }
    }

    private func vendorSubtitle(_ conn: VendorConnection) -> String {
        if !conn.isActive { return conn.lastError ?? (conn.isLinked ? "No longer linked. Link it again" : "The vendor refused the key") }
        let count = conn.mailboxes ?? 0
        // A missing auto_add is unknown, never off.
        let auto = !conn.isLinked ? "" : conn.autoAdd.map { $0 ? ", adds new ones automatically" : ", auto-add off" } ?? ", auto-add unknown"
        return "\(MailboxSourceText.vendorName(conn.vendor)), \(MailboxSourceText.mailboxes(count)) connected\(auto)"
    }

    private func load() async {
        issue = nil
        let org = env.session.currentOrgID
        if org != loadedOrg {
            vendors = nil
            imports = nil
            loadedOrg = org
        }
        async let vendorLoad: VendorList = env.api.get("emails/vendors")
        async let importLoad = WorkspaceQuery("emails/imports", query: ["limit": "5"]).fetch(env.api)
        do {
            let loaded = try await (vendorLoad, importLoad)
            guard env.session.currentOrgID == org else { return }
            vendors = loaded.0.data
            imports = loaded.1.rows
        } catch is CancellationError {
            return
        } catch {
            issue = error.localizedDescription
        }
    }
}

// MARK: - Shared pieces

enum MailboxSourceText {
    static func mailboxes(_ n: Int) -> String { "\(n) \(n == 1 ? "mailbox" : "mailboxes")" }

    static func vendorName(_ id: String) -> String {
        switch id.lowercased() {
        case "graphkit": "GraphKit"
        case "inboxkit": "InboxKit"
        case "zapmail": "Zapmail"
        case "": "Vendor"
        default: id.workspaceLabel
        }
    }

    static func provider(_ id: String) -> String {
        switch id {
        case "gmail": "Google"
        case "outlook": "Microsoft"
        case "smtp_imap": "IMAP and SMTP"
        case "vendor": "Inbox vendor"
        default: id.workspaceLabel
        }
    }

    /// A server timestamp as a short relative phrase, or empty when absent.
    static func when(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
        guard let date else { return "" }
        return date.formatted(.relative(presentation: .named))
    }

    static func color(_ status: String) -> Color {
        switch status {
        case "active", "connected", "completed", "updated", "pending": WTheme.positive
        case "running", "connecting", "queued": WTheme.accentDeep
        case "failed", "invalid", "needs_signin": WTheme.negative
        case "exhausted", "skipped": WTheme.warning
        default: WTheme.inkSecondary
        }
    }
}

/// A status word in its tone.
struct MailboxSourceStatus: View {
    let status: String
    var body: some View {
        Text(status.workspaceLabel)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .foregroundStyle(MailboxSourceText.color(status))
            .background(MailboxSourceText.color(status).opacity(0.12), in: Capsule())
    }
}

/// A detail screen about one workspace's record goes back when the workspace changes underneath it.
struct MailboxSourceWorkspaceBound: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var org: String?

    func body(content: Content) -> some View {
        content
            .onAppear { if org == nil { org = env.session.currentOrgID } }
            .onChange(of: env.session.currentOrgID) { _, now in
                if let org, org != now { dismiss() }
            }
    }
}

extension View {
    func boundToWorkspace() -> some View { modifier(MailboxSourceWorkspaceBound()) }
}

/// A link URL shown once and never stored; a copy stays on device and expires from the clipboard after ten minutes.
struct MailboxOneTimeLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let url: String
    let note: String
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    SensitiveValueText(value: url)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(WTheme.ink)
                } footer: {
                    Text(note)
                }
                Section {
                    Button {
                        copy()
                    } label: {
                        Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .frame(minHeight: 44)
                    if let link = URL(string: url) {
                        ShareLink(item: link) { Label("Share link", systemImage: "square.and.arrow.up") }
                            .frame(minHeight: 44)
                    }
                } footer: {
                    Text("This is the only time the link is shown. Anyone with it can use it until it expires or you revoke it.")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sensoryFeedback(.success, trigger: copied)
        }
        .interactiveDismissDisabled()
    }

    private func copy() {
        UIPasteboard.general.setItems([[UTType.plainText.identifier: url]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
        copied = true
    }
}

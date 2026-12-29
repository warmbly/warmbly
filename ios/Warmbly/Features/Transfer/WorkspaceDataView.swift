import Combine
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

/// Workspace archive export and import, owner-only since an archive can carry every mailbox credential.
struct WorkspaceDataView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        if env.session.isOwner {
            ArchiveListView()
        } else {
            ContentUnavailableView {
                Label("Owner only", systemImage: "lock")
            } description: {
                Text("Only the workspace owner can export or import workspace data. An export contains every contact, message and mailbox credential in the workspace, so it is held to the same bar as deleting it.")
            }
            .navigationTitle("Workspace data")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}


/// The catalog and both job lists, refetched every two seconds while any job is still moving.
@MainActor @Observable
final class ArchiveStore {
    private(set) var catalog: [ArchiveGroup] = []
    private(set) var minPassphrase = 12
    private(set) var retentionDays = 7
    private(set) var exports: [WorkspaceDocument] = []
    private(set) var imports: [WorkspaceDocument] = []
    private(set) var loaded = false
    private(set) var issue: String?
    /// A job seen moving that has since failed, waiting for the owner to acknowledge it.
    var failure: String?
    private var seenActive = Set<String>()
    /// The member and workspace the lists were read for; nothing read for another is kept.
    private var owner: WorkspaceOwner?

    var active: Bool { (exports + imports).contains(where: \.transferActive) }

    func reset(for owner: WorkspaceOwner?) {
        guard owner != self.owner else { return }
        self.owner = owner
        catalog = []
        clearLists()
        issue = nil
    }

    private func clearLists() {
        exports = []
        imports = []
        loaded = false
        failure = nil
        seenActive = []
    }

    func load(_ api: APIClient, for owner: WorkspaceOwner?) async {
        guard let owner, owner == self.owner else { return }
        do {
            try await WorkspaceContext.$owner.withValue(owner) {
                if catalog.isEmpty {
                    let groups: WorkspaceValue = try await api.get("organization/current/transfer/groups")
                    let root = groups.record
                    guard owner == self.owner else { return }
                    catalog = root.rows("groups").map(ArchiveGroup.init).filter { !$0.id.isEmpty }
                    minPassphrase = root.int("min_passphrase", 12)
                    retentionDays = root.int("retention_days", 7)
                }
                async let exportList: WorkspaceValue = api.get("organization/current/export")
                async let importList: WorkspaceValue = api.get("organization/current/import")
                let (e, i) = try await (exportList, importList)
                try Task.checkCancellation()
                guard owner == self.owner else { return }
                let nextExports = e.record.rows("data")
                let nextImports = i.record.rows("data")
                noteFailures(nextExports, kind: "Export")
                noteFailures(nextImports, kind: "Import")
                exports = nextExports
                imports = nextImports
                loaded = true
                issue = nil
            }
        } catch is CancellationError {
        } catch let failure as APIError {
            guard !Task.isCancelled, owner == self.owner else { return }
            if case .server(let status, _) = failure, status == 403 || status == 401 {
                // Access was withdrawn: the archives already shown are no longer this member's to see.
                catalog = []
                clearLists()
            }
            issue = failure.localizedDescription
        } catch {
            if !Task.isCancelled, owner == self.owner { issue = error.localizedDescription }
        }
    }

    /// Finds an import this member made from `bytes` of upload with this conflict policy that was not listed before it was sent.
    func findImport(_ api: APIClient, for owner: WorkspaceOwner, bytes: Int64, strategy: String, excluding before: Set<String>) async throws -> WorkspaceDocument? {
        let list: WorkspaceValue = try await WorkspaceContext.$owner.withValue(owner) { try await api.get("organization/current/import") }
        return list.record.rows("data").first { job in
            !before.contains(job.recordID) && job.text("requested_by") == owner.userID
                && job.int64Bytes == bytes && job.text("conflict_strategy") == strategy
        }
    }

    private func noteFailures(_ rows: [WorkspaceDocument], kind: String) {
        for row in rows {
            let id = row.recordID
            if row.transferActive {
                seenActive.insert(id)
            } else if seenActive.remove(id) != nil, row.text("status") == "failed" {
                failure = "\(kind) failed. " + row.text("error_message", "No reason was given.")
            }
        }
    }
}

/// A downloaded archive waiting in scratch for the member to place it, tied to the run that fetched it.
private struct SavedArchive: Equatable {
    let id = UUID()
    let url: URL
}

/// A delete the member confirmed, fixed to the archive and workspace it was asked for.
private struct ArchiveDeletion: Identifiable {
    let id = UUID()
    let job: WorkspaceDocument
    let org: String?
}

private struct ArchiveListView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var store = ArchiveStore()
    @State private var revision = 0
    @State private var download = TransferRunner()
    /// The archive the open Files picker was shown for; only its answer removes anything.
    @State private var saving: SavedArchive?
    @State private var moving = false
    @State private var deleting: ArchiveDeletion?
    @State private var delete = WorkspaceAction()

    private var viewer: WorkspaceOwner? {
        guard env.session.phase == .ready, let user = env.session.user?.id, let org = env.session.currentOrgID else { return nil }
        return WorkspaceOwner(userID: user, orgID: org)
    }

    private struct Key: Equatable {
        let owner: WorkspaceOwner?
        let revision: Int
    }

    var body: some View {
        List {
            if let issue = store.issue {
                Section {
                    Label(store.loaded ? "Couldn't refresh. Showing the last list loaded." : issue, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                    Button("Try again") { revision += 1 }
                }
            }
            Section {
                NavigationLink {
                    ArchiveExportView(store: store)
                } label: {
                    WorkspaceRow("New export", "Write the workspace to one archive file", symbol: "square.and.arrow.up", color: WTheme.accentDeep)
                }
                .disabled(store.catalog.isEmpty || download.running || moving)
                NavigationLink {
                    ArchiveImportView(store: store)
                } label: {
                    WorkspaceRow("Import an archive", "Check it first. Nothing is written until you confirm", symbol: "square.and.arrow.down", color: WTheme.special)
                }
                .disabled(store.catalog.isEmpty || download.running || moving)
            } footer: {
                Text("Move this workspace to or from another Warmbly instance. Archives are kept for \(store.retentionDays) days.")
            }
            if download.running {
                Section("Downloading") { TransferProgressRow(runner: download) }
            }
            Section("Exports") {
                if store.loaded, store.exports.isEmpty {
                    Text("No exports yet.").foregroundStyle(.secondary)
                }
                ForEach(WorkspaceKeyedRow.key(store.exports)) { item in
                    exportRow(item.row)
                }
            }
            Section("Imports") {
                if store.loaded, store.imports.isEmpty {
                    Text("No imports yet.").foregroundStyle(.secondary)
                }
                ForEach(WorkspaceKeyedRow.key(store.imports)) { item in
                    ArchiveJobRow(job: item.row, title: importTitle(item.row), detail: importDetail(item.row))
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if !store.loaded, store.issue == nil { ProgressView() } }
        .navigationTitle("Workspace data")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(owner: viewer, revision: revision)) {
            TransferScratch.purge(olderThan: 6 * 3600)
            let owner = viewer
            store.reset(for: owner)
            await store.load(env.api, for: owner)
            // A running job has no realtime event of its own, so its progress is polled until it settles.
            while store.active, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await store.load(env.api, for: owner)
            }
        }
        .refreshable { await store.load(env.api, for: viewer) }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
        .alert("Transfer failed", isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
            Button("OK") { store.failure = nil }
        } message: { Text(store.failure ?? "") }
        .confirmationDialog("Delete this archive?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { pending in
            Button("Delete archive", role: .destructive) { remove(pending) }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text("The export from \(TransferFormat.when(pending.job.text("created_at"))) is removed from storage and cannot be downloaded again.")
        }
        .fileMover(isPresented: $moving, file: saving?.url) { [shown = saving] result in
            settle(shown, failure: { if case .failure(let error) = result { return error } else { return nil } }())
        } onCancellation: { [shown = saving] in
            settle(shown, failure: nil)
        }
        // An archive downloaded for a member or workspace that is no longer open is not offered to the next one.
        .onChange(of: env.session.currentOrgID) { discardSaving() }
        .onChange(of: env.session.user?.id) { discardSaving() }
        .onDisappear { if !moving { discardSaving() } }
        .transferRunner(download)
        .workspaceAction(delete)
    }

    @ViewBuilder private func exportRow(_ job: WorkspaceDocument) -> some View {
        let completed = job.text("status") == "completed"
        let running = job.transferActive
        ArchiveJobRow(job: job, title: "Export", detail: exportDetail(job))
            .contextMenu {
                if completed { Button("Download", systemImage: "square.and.arrow.down") { fetch(job) }.disabled(download.running || moving) }
                if !running { Button("Delete", systemImage: "trash", role: .destructive) { ask(job) } }
            }
            .swipeActions {
                if !running { Button("Delete", systemImage: "trash", role: .destructive) { ask(job) } }
                if completed, !download.running, !moving {
                    Button("Download", systemImage: "square.and.arrow.down") { fetch(job) }.tint(WTheme.accentDeep)
                }
            }
        if completed {
            Button("Download archive", systemImage: "square.and.arrow.down") { fetch(job) }
                .buttonStyle(.borderless)
                .disabled(download.running || moving)
                .frame(minHeight: 44)
        }
    }

    private func exportDetail(_ job: WorkspaceDocument) -> String {
        guard job.text("status") == "completed" else { return "" }
        return [
            "\(TransferFormat.count(job.transferTotal("row_counts"))) rows",
            TransferFormat.bytes(job.int64Bytes),
            job.flag("include_secrets") ? "with credentials" : "no credentials",
            TransferFormat.expiry(job.text("expires_at")),
        ].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func importTitle(_ job: WorkspaceDocument) -> String {
        let source = job.object("source_manifest").text("organization_name")
        return source.isEmpty ? "Import" : "Import from \(source)"
    }

    private func importDetail(_ job: WorkspaceDocument) -> String {
        job.text("status") == "completed" ? "\(TransferFormat.count(job.transferTotal("row_counts"))) rows applied" : ""
    }

    /// Removes the picker's file once it answers, only when it is still the one this view holds.
    private func settle(_ shown: SavedArchive?, failure: Error?) {
        guard let shown else { return }
        TransferScratch.remove(shown.url)
        guard shown == saving else { return }
        saving = nil
        if let failure { download.error = failure.localizedDescription }
    }

    private func discardSaving() {
        moving = false
        if let saving { TransferScratch.remove(saving.url) }
        saving = nil
    }

    private func ask(_ job: WorkspaceDocument) {
        deleting = ArchiveDeletion(job: job, org: env.session.currentOrgID)
    }

    private func remove(_ pending: ArchiveDeletion) {
        let id = pending.job.recordID
        delete.run({
            try await env.api.change(.delete, "organization/current/export/\(id)")
        }, in: pending.org)
    }

    /// Streams the archive to protected scratch, checks its digest, then hands it to Files.
    private func fetch(_ job: WorkspaceDocument) {
        guard !download.running, !moving else { return }
        guard let binding = download.bindingNow(in: env.session.currentOrgID) else {
            download.error = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        discardSaving()
        let id = job.recordID
        let fallback = "workspace-\(id.prefix(8)).warmbly.zip"
        let expectedDigest = job.text("archive_sha256")
        let api = env.api
        download.start("Downloading the archive", binding: binding) { runner in
            let file = try await api.downloadFile("organization/current/export/\(id)/download", progress: runner.progress)
            do {
                if let expected = (file.sha256 ?? expectedDigest).transferNonEmpty {
                    runner.setStage("Checking the archive")
                    let digest = try await ArchiveDigest.sha256(file.url)
                    try await runner.ensureCurrent()
                    guard digest.caseInsensitiveCompare(expected) == .orderedSame else {
                        throw WorkspaceIssue("The download did not match the archive on the server. Try again.")
                    }
                }
                try await runner.ensureCurrent()
                let named = file.url.deletingLastPathComponent().appending(path: file.filename ?? fallback)
                if named != file.url { try FileManager.default.moveItem(at: file.url, to: named) }
                saving = SavedArchive(url: named)
                moving = true
            } catch {
                TransferScratch.remove(file.url)
                throw error
            }
        }
    }
}

/// One export or import: status, timing, progress while it runs, and what went wrong.
private struct ArchiveJobRow: View {
    let job: WorkspaceDocument
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title).font(.body.weight(.medium)).foregroundStyle(WTheme.ink)
                TransferStatusLabel(status: job.text("status"))
                Spacer(minLength: 0)
            }
            Text(TransferFormat.when(job.text("created_at"))).font(.footnote).foregroundStyle(WTheme.inkSecondary)
            if !detail.isEmpty {
                Text(detail).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
            }
            if job.transferActive {
                ProgressView(value: Double(max(2, min(100, job.int("progress_percent")))), total: 100) {
                    Text("\(job.int("progress_percent"))% · \(job.text("progress_stage", "starting"))")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            }
            if job.text("status") == "failed", !job.text("error_message").isEmpty {
                Label(job.text("error_message"), systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.negative)
            }
            ForEach(Array(job.strings("warnings").enumerated()), id: \.offset) { _, warning in
                Label(warning, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

enum ArchiveDigest {
    /// Hashes a file in chunks, so a multi-gigabyte archive never sits in memory.
    static func sha256(_ url: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private extension String {
    var transferNonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Export

private struct ArchiveExportView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: ArchiveStore
    @State private var selected = Set<String>()
    @State private var includeSecrets = false
    @State private var passphrase = ""
    @State private var repeated = ""
    @State private var confirming = false
    @State private var action = WorkspaceAction()
    @State private var started = false

    private var tooShort: Bool { !passphrase.isEmpty && passphrase.count < store.minPassphrase }
    private var mismatch: Bool { !repeated.isEmpty && passphrase != repeated }
    private var valid: Bool {
        !store.catalog.isEmpty && (!includeSecrets || (passphrase.count >= store.minPassphrase && passphrase == repeated))
    }

    var body: some View {
        Form {
            Section {
                ArchiveGroupPicker(groups: store.catalog, catalog: store.catalog, selected: $selected)
            } header: {
                Text("What to include")
            } footer: {
                Text("Everything is on by default: an archive that quietly leaves data behind is worse than one that takes a while.")
            }
            Section {
                Toggle("Include mailbox credentials", isOn: $includeSecrets)
                if includeSecrets {
                    SecureField("Passphrase (at least \(store.minPassphrase) characters)", text: $passphrase)
                        .textContentType(.newPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Repeat the passphrase", text: $repeated)
                        .textContentType(.newPassword)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            } footer: {
                if includeSecrets {
                    Text(tooShort ? "Use at least \(store.minPassphrase) characters."
                         : mismatch ? "The two passphrases do not match."
                         : "Warmbly never stores this passphrase. Lose it and the credentials in the archive cannot be recovered, so you would have to export again.")
                        .foregroundStyle(tooShort || mismatch ? WTheme.negative : WTheme.inkSecondary)
                } else {
                    Text("Mailbox passwords, OAuth tokens and integration keys can be sealed into the archive under a passphrase you choose. Leave this off and mailboxes arrive needing a reconnect.")
                }
            }
            Section {
                Button("Start export") {
                    if includeSecrets { confirming = true } else { start() }
                }
                .disabled(!valid || started)
            } footer: {
                Text("Large workspaces take a while. The export keeps running if you leave.")
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("New export")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if selected.isEmpty { selected = ArchiveGroup.expand(Set(store.catalog.map(\.id)), store.catalog) }
        }
        .onChange(of: includeSecrets) {
            if !includeSecrets { passphrase = ""; repeated = "" }
        }
        .onChange(of: env.session.currentOrgID) { dismiss() }
        .onChange(of: env.session.user?.id) { passphrase = ""; repeated = ""; dismiss() }
        .onChange(of: env.session.isOwner) { if !env.session.isOwner { passphrase = ""; repeated = ""; dismiss() } }
        .onDisappear { passphrase = ""; repeated = "" }
        .confirmationDialog("Export with credentials?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Start export") { start() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This archive will contain every mailbox password and access token in the workspace, protected only by the passphrase you just typed. Anyone with both the file and the passphrase can send mail as these mailboxes.")
        }
        .workspaceAction(action)
    }

    private func start() {
        var body: WorkspaceDocument = [
            "groups": .strings(Array(ArchiveGroup.expand(selected, store.catalog)).sorted()),
            "include_secrets": .bool(includeSecrets),
        ]
        if includeSecrets { body["passphrase"] = .string(passphrase) }
        action.run({
            guard !started else { return }
            try await env.api.change(.post, "organization/current/export", body)
            started = true
            passphrase = ""
            repeated = ""
            dismiss()
        }, in: env.session.currentOrgID)
    }
}


// MARK: - Import

/// A file the member picked, and for whom; nothing from it is used once that member, workspace or server is gone.
private struct PickedArchive: Equatable {
    let id = UUID()
    let url: URL
    let name: String
    let bytes: Int64?
    let binding: TransferBinding
}

/// A preflight answer and its inputs; the import sends exactly these bytes and passphrase in this scope, or nothing.
private struct ImportReview: Equatable {
    let id = UUID()
    let pick: PickedArchive
    let snapshot: TransferSnapshot
    let report: WorkspaceDocument
    let passphrase: String
    let binding: TransferBinding

    static func == (a: ImportReview, b: ImportReview) -> Bool { a.id == b.id }
}

/// The import the member confirmed, fixed when the confirmation was shown.
private struct ImportPlan: Identifiable, Equatable {
    let id = UUID()
    let review: ImportReview
    let groups: [String]
    let overwrite: Bool
    let conflicts: Int

    var strategy: String { overwrite ? "overwrite" : "skip" }
}

/// What happened to an import whose answer never arrived. The route has no idempotency key, so it is never resent on its own.
private enum ImportOutcome: Equatable {
    /// Sent, answer lost; `before` is the import list as it was just before sending.
    case unknown(ImportPlan, before: Set<String>)
    /// The server lists it, so it is running or done.
    case found(String)
    /// The server did not list it when asked; it may still appear while a large upload is being stored.
    case notFound(ImportPlan, before: Set<String>)
}

private struct ArchiveImportView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: ArchiveStore
    @State private var pick: PickedArchive?
    /// The private copy the check read; reused by every later check and by the import itself.
    @State private var snapshot: TransferSnapshot?
    @State private var pickFor: TransferBinding?
    @State private var picking = false
    @State private var passphrase = ""
    @State private var review: ImportReview?
    @State private var selected = Set<String>()
    @State private var overwrite = false
    @State private var confirming: ImportPlan?
    @State private var typing: ImportPlan?
    @State private var outcome: ImportOutcome?
    @State private var runner = TransferRunner()
    @State private var started = false

    private static let uploadCap: Int64 = 8 << 30

    private var report: WorkspaceDocument? { review?.report }
    private var archive: WorkspaceDocument { report?.object("archive") ?? [:] }
    private var conflictTotal: Int { report?.transferTotal("conflicts") ?? 0 }
    private var archiveGroups: [ArchiveGroup] {
        let carried = Set(archive.strings("groups"))
        return store.catalog.filter { carried.contains($0.id) }
    }
    private var unresolved: Bool {
        if case .unknown = outcome { return true }
        return false
    }

    var body: some View {
        Form {
            Section {
                Button {
                    choose()
                } label: {
                    WorkspaceRow(pick?.name ?? "Choose an archive",
                                 pick == nil ? "A .warmbly.zip file exported from this or another instance." : TransferFormat.bytes(snapshot?.bytes ?? pick?.bytes),
                                 symbol: "doc.zipper", color: WTheme.accentDeep)
                }
                .buttonStyle(.borderless)
                .disabled(runner.running || started || unresolved)
                if pick != nil {
                    SecureField("Export passphrase, if it carries credentials", text: $passphrase)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(runner.running || started)
                    Button(review == nil ? "Check this archive" : "Check again") { check() }
                        .disabled(runner.running || started || unresolved)
                }
            } footer: {
                Text("Checking reads a private copy of the file and reports what it would do without writing anything. The import sends that same copy.")
            }
            if runner.running {
                Section { TransferProgressRow(runner: runner) }
            }
            if let outcome { outcomeSection(outcome) }
            if let review, !started {
                summary(review.report)
                Section {
                    ArchiveGroupPicker(groups: archiveGroups, catalog: store.catalog, selected: $selected)
                } header: {
                    Text("What to apply")
                }
                Section {
                    Picker("Rows that already exist here", selection: $overwrite) {
                        Text("Keep what is here").tag(false)
                        Text("Replace with the archive").tag(true)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Rows that already exist here")
                } footer: {
                    Text(overwrite ? "Existing rows are overwritten by the archive's versions. This cannot be undone."
                         : "The archive only adds rows this workspace does not already have.")
                        .foregroundStyle(overwrite ? WTheme.negative : WTheme.inkSecondary)
                }
                Section {
                    Button("Import into this workspace", role: overwrite ? .destructive : nil) { confirm(review) }
                        .disabled(runner.running || started || unresolved || archiveGroups.isEmpty)
                } footer: {
                    Text(passphrase != review.passphrase
                         ? "The passphrase changed since the check. Check the archive again before importing."
                         : "Applied in one transaction: it either lands completely or not at all. Keep the app open until the upload finishes. Cancel stops the upload, but once the server has it the import still runs.")
                        .foregroundStyle(passphrase != review.passphrase ? WTheme.warning : WTheme.inkSecondary)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Import an archive")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(runner.running)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.zip, .data]) { result in
            let chosenFor = pickFor
            pickFor = nil
            switch result {
            case .success(let url): adopt(url, for: chosenFor)
            case .failure(let error): runner.error = error.localizedDescription
            }
        }
        .confirmationDialog("Import this archive?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { plan in
            Button(plan.overwrite ? "Import and replace" : "Import", role: plan.overwrite ? .destructive : nil) { apply(plan) }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text(planSummary(plan))
        }
        .sheet(item: $typing) { plan in
            TypedConfirmSheet(
                title: "Replace existing rows",
                message: "This will replace \(TransferFormat.count(plan.conflicts)) existing row(s) in this workspace with the versions in \"\(plan.review.pick.name)\". That cannot be undone.",
                word: "replace",
                action: "Replace and import",
                confirm: { apply(plan) }
            )
        }
        .onChange(of: env.session.currentOrgID) { leave() }
        .onChange(of: env.session.user?.id) { leave() }
        .onChange(of: env.session.isOwner) { if !env.session.isOwner { leave() } }
        .onChange(of: runner.running) {
            // An import whose answer was lost is looked up once the run has stopped, never resent.
            if !runner.running, unresolved { lookUp() }
        }
        .onAppear { snapshot?.keepAlive() }
        .onDisappear { clear() }
        .transferRunner(runner)
    }

    @ViewBuilder private func outcomeSection(_ outcome: ImportOutcome) -> some View {
        Section("Import status") {
            switch outcome {
            case .unknown:
                Label("The upload ended without an answer, so Warmbly can't tell yet whether the import started. It is not sent again on its own.",
                      systemImage: "questionmark.circle")
                    .foregroundStyle(WTheme.warning)
                Button("Check import status", systemImage: "arrow.clockwise") { lookUp() }
                    .disabled(runner.running)
                    .frame(minHeight: 44)
            case .found(let status):
                Label("The import reached the server (\(status.workspaceLabel.lowercased())). Follow it in the Imports list.",
                      systemImage: "checkmark.circle")
                    .foregroundStyle(WTheme.positive)
                Button("Done") { dismiss() }.frame(minHeight: 44)
            case .notFound:
                Label("No import from that upload is listed. A large upload can take a few minutes to be stored before it appears, so check again before importing a second time.",
                      systemImage: "info.circle")
                    .foregroundStyle(WTheme.inkSecondary)
                Button("Check again", systemImage: "arrow.clockwise") { lookUp() }
                    .disabled(runner.running)
                    .frame(minHeight: 44)
            }
        }
    }

    @ViewBuilder private func summary(_ report: WorkspaceDocument) -> some View {
        let unknown = report.rows("unknown_members")
        Section("This archive") {
            LabeledContent("Workspace", value: archive.text("organization_name", "Unnamed"))
            LabeledContent("Exported", value: TransferFormat.when(archive.text("exported_at")))
            LabeledContent("Rows", value: TransferFormat.count(archive.transferTotal("row_counts")))
            LabeledContent("Attachments", value: archive.text("blob_count", "0"))
            if !archive.text("source_instance").isEmpty {
                LabeledContent("From", value: archive.text("source_instance"))
            }
            Label(credentialsNote(report), systemImage: archive.flag("has_secrets") ? "key" : "key.slash")
                .font(.subheadline)
                .foregroundStyle(archive.flag("has_secrets") && !report.flag("secrets_unsealed") ? WTheme.warning : WTheme.inkSecondary)
            if conflictTotal > 0 {
                Label("\(TransferFormat.count(conflictTotal)) row(s) in the archive already exist in this workspace.", systemImage: "square.on.square")
                    .font(.subheadline).foregroundStyle(WTheme.warning)
            }
            if !unknown.isEmpty {
                let names = unknown.prefix(3).map { $0.text("email") }.joined(separator: ", ")
                Label("\(unknown.count) member(s) have no account on this instance (\(names)\(unknown.count > 3 ? ", …" : "")). Their rows will be reassigned to you.",
                      systemImage: "person.crop.circle.badge.questionmark")
                    .font(.subheadline).foregroundStyle(WTheme.warning)
            }
            if !report.strings("skipped_tables").isEmpty {
                Label("Not applied here: \(report.strings("skipped_tables").joined(separator: ", "))", systemImage: "minus.circle")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
            ForEach(Array(report.strings("warnings").enumerated()), id: \.offset) { _, warning in
                Label(warning, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(WTheme.warning)
            }
        }
    }

    private func credentialsNote(_ report: WorkspaceDocument) -> String {
        guard archive.flag("has_secrets") else {
            return "This archive carries no credentials, so mailboxes will arrive needing a reconnect."
        }
        return report.flag("secrets_unsealed")
            ? "Credentials are sealed in this archive and your passphrase opens them, so mailboxes will arrive connected."
            : "Credentials are sealed in this archive, but the passphrase above does not open them. Without it mailboxes arrive needing a reconnect."
    }

    private func planSummary(_ plan: ImportPlan) -> String {
        let source = plan.review.report.object("archive").text("organization_name", "the archive")
        let groups = store.catalog.filter { plan.groups.contains($0.id) }.map(\.label).joined(separator: ", ")
        let existing = plan.overwrite ? "Rows that already exist here are replaced." : "Rows that already exist here are kept."
        return "This adds \(groups.isEmpty ? "the selected data" : groups) from \"\(source)\" to this workspace. \(existing)"
    }

    // MARK: Choosing

    private func choose() {
        guard let binding = runner.bindingNow(in: env.session.currentOrgID) else {
            runner.error = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        pickFor = binding
        picking = true
    }

    /// The picker answered: the file belongs to whoever opened it, and only while they are still the one here.
    private func adopt(_ url: URL, for binding: TransferBinding?) {
        guard let binding, runner.stillOpen(binding) else {
            runner.error = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
        if let size, size > Self.uploadCap {
            runner.error = TransferSnapshot.Failure.tooLarge(Self.uploadCap).localizedDescription
            return
        }
        dropFile()
        outcome = nil
        pick = PickedArchive(url: url, name: Multipart.safeFilename(url.lastPathComponent, fallback: "archive.zip"), bytes: size, binding: binding)
    }

    /// Forgets the file, its private copy and the check made from it.
    private func dropFile() {
        runner.abandon()
        snapshot?.discard()
        snapshot = nil
        pick = nil
        review = nil
        confirming = nil
        typing = nil
    }

    private func clear() {
        dropFile()
        pickFor = nil
        picking = false
        passphrase = ""
    }

    private func leave() {
        clear()
        outcome = nil
        dismiss()
    }

    // MARK: Checking

    private func check() {
        guard let pick, !runner.running, !started, !unresolved else { return }
        // A check is a read: it runs for the member who picked the file, under the sign-in open now.
        guard let binding = runner.bindingNow(in: env.session.currentOrgID), binding.owner == pick.binding.owner,
              binding.origin == pick.binding.origin else {
            runner.error = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        let phrase = passphrase
        let form: [String: String] = phrase.isEmpty ? [:] : ["passphrase": phrase]
        let held = snapshot
        let api = env.api
        let catalog = store.catalog
        review = nil
        runner.start(held == nil ? "Preparing the archive" : "Checking the copy", binding: binding) { runner in
            let copy: TransferSnapshot
            if let held {
                try await held.verify()
                copy = held
            } else {
                let made = try await TransferSnapshot.capture(pick.url, limit: Self.uploadCap)
                do {
                    try await runner.ensureCurrent()
                } catch {
                    made.discard()
                    throw error
                }
                guard self.pick == pick, snapshot == nil else {
                    made.discard()
                    throw CancellationError()
                }
                snapshot = made
                copy = made
            }
            runner.setStage("Uploading for the check")
            let result: WorkspaceValue = try await api.uploadMultipartFile(
                "organization/current/import/preflight", fields: form, file: copy.upload,
                progress: runner.progress(then: "Reading the archive"))
            try await runner.ensureCurrent()
            guard self.pick == pick, snapshot == copy, let bound = runner.binding else { throw CancellationError() }
            review = ImportReview(pick: pick, snapshot: copy, report: result.record, passphrase: phrase, binding: bound)
            overwrite = false
            selected = ArchiveGroup.expand(Set(result.record.object("archive").strings("groups")), catalog)
        }
    }

    // MARK: Importing

    private func confirm(_ review: ImportReview) {
        guard passphrase == review.passphrase else {
            runner.error = "The passphrase changed since the check. Check the archive again first."
            return
        }
        guard runner.stillOpen(review.binding) else {
            self.review = nil
            runner.error = "The workspace changed since the check. Check the archive again first."
            return
        }
        let carried = Set(archiveGroups.map(\.id))
        let groups = ArchiveGroup.expand(selected, store.catalog).intersection(carried)
        guard !groups.isEmpty else { return }
        let plan = ImportPlan(review: review, groups: Array(groups).sorted(), overwrite: overwrite, conflicts: conflictTotal)
        if plan.overwrite && plan.conflicts > 0 { typing = plan } else { confirming = plan }
    }

    private func apply(_ plan: ImportPlan) {
        confirming = nil
        typing = nil
        guard !runner.running, !started, !unresolved, review == plan.review, passphrase == plan.review.passphrase else {
            runner.error = "The archive or its options changed since you confirmed. Review them and confirm again."
            return
        }
        let options: WorkspaceDocument = [
            "groups": .strings(plan.groups),
            "conflict_strategy": .string(plan.strategy),
        ]
        guard let json = try? APIClient.encoder.encode(options) else { return }
        var fields = ["options": String(decoding: json, as: UTF8.self)]
        if !plan.review.passphrase.isEmpty { fields["passphrase"] = plan.review.passphrase }
        let form = fields
        let api = env.api
        // The fresh-sign-in retry reruns this whole closure: it was refused, so nothing had been created.
        runner.start("Checking the copy", binding: plan.review.binding) { runner in
            try await plan.review.snapshot.verify()
            try await runner.ensureCurrent()
            guard review == plan.review else {
                throw WorkspaceIssue("The check changed. Review it and confirm again.")
            }
            let listed: WorkspaceValue = try await api.get("organization/current/import")
            let before = Set(listed.record.rows("data").map(\.recordID))
            try await runner.ensureCurrent()
            runner.setStage("Uploading the archive")
            do {
                let _: WorkspaceValue = try await api.uploadMultipartFile(
                    "organization/current/import", fields: form, file: plan.review.snapshot.upload,
                    progress: runner.progress(then: "Starting the import"))
            } catch {
                guard Self.mayHaveLanded(error), runner.binding == plan.review.binding else { throw error }
                outcome = .unknown(plan, before: before)
                throw WorkspaceIssue("The upload ended without an answer. Warmbly will check whether the import started; it won't send it again on its own.")
            }
            try await runner.ensureCurrent()
            finish()
        }
    }

    private func finish() {
        started = true
        passphrase = ""
        review = nil
        snapshot?.discard()
        snapshot = nil
        NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
        dismiss()
    }

    /// An answer that never arrived, or a gateway that dropped it: the server may have created the job anyway.
    private static func mayHaveLanded(_ error: Error) -> Bool {
        switch error {
        case is CancellationError: return true
        case let failure as APIError:
            switch failure {
            case .network, .decoding: return true
            case .server(let status, _): return [408, 502, 503, 504].contains(status)
            default: return false
            }
        default: return false
        }
    }

    /// Reads the import list to settle an unknown outcome; a read only, so it is safe to repeat.
    private func lookUp() {
        let plan: ImportPlan, before: Set<String>
        switch outcome {
        case .unknown(let p, let b), .notFound(let p, let b):
            plan = p
            before = b
        default: return
        }
        guard !runner.running else { return }
        let asked = outcome
        let api = env.api
        let store = store
        runner.start("Looking for the import", binding: plan.review.binding) { runner in
            let match = try await store.findImport(api, for: plan.review.binding.owner, bytes: plan.review.snapshot.bytes,
                                                   strategy: plan.strategy, excluding: before)
            try await runner.ensureCurrent()
            guard outcome == asked else { return }
            if let match {
                outcome = .found(match.text("status"))
                started = true
                passphrase = ""
                review = nil
                snapshot?.discard()
                snapshot = nil
                NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
            } else {
                outcome = .notFound(plan, before: before)
            }
        }
    }
}

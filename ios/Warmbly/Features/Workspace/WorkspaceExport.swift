import Foundation
import SwiftUI

/// Saves a server-built file to Files via protected scratch, bound to the tap's scope and removed after saving or closing.
struct WorkspaceExport: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let path: String
    var filename: String
    var query: [String: String] = [:]
    var bodyFields: WorkspaceDocument?
    @State private var request: WorkspaceExportRequest?

    var body: some View {
        Button(title, systemImage: "square.and.arrow.down") {
            guard request == nil, env.session.phase == .ready, !env.session.isSwitchingOrganization,
                  let userID = env.session.user?.id, let org = env.session.currentOrgID else { return }
            if WorkspaceExportRequest.protects(path), !ContactExportAccess.allowed(env.session) { return }
            request = WorkspaceExportRequest(
                title: title, path: path, query: query, body: bodyFields, access: env.session.shellIdentity,
                filename: WorkspaceExportRequest.safeName(filename),
                binding: TransferBinding(owner: WorkspaceOwner(userID: userID, orgID: org), origin: APIClient.originKey())
            )
        }
        .disabled(env.session.currentOrgID == nil)
        .sheet(item: $request) { WorkspaceExportSheet(request: $0) }
    }
}

/// What the member asked for, fixed at the tap: a later edit of the form does not change a running export.
struct WorkspaceExportRequest: Identifiable {
    let id = UUID()
    let title: String
    let path: String
    let query: [String: String]
    let body: WorkspaceDocument?
    /// The member's roles and scope at the tap; a contacts export is void once they change.
    let access: String
    let filename: String
    /// Who, where and which server it was asked for; the sign-in is added by the first run and kept.
    let binding: TransferBinding

    var owner: WorkspaceOwner { binding.owner }

    /// Exports that carry contact data and need View contacts outside restricted scope at every step.
    static func protects(_ path: String) -> Bool { path == "contacts/export" }

    var contacts: Bool { Self.protects(path) }

    /// How many ids an explicit contacts export named, so a shorter file can be explained.
    var chosenIDs: Int? {
        guard contacts, body?["scope"] == .string("selected"), let ids = body?["contact_ids"]?.items, !ids.isEmpty else { return nil }
        return ids.count
    }

    /// Why this export may no longer run or be offered, or nil.
    @MainActor func refusal(_ session: SessionStore) -> String? {
        guard contacts else { return nil }
        guard session.shellIdentity == access, !session.isSwitchingOrganization else {
            return "Your role, access or workspace changed since this export started, so the file was discarded."
        }
        guard ContactExportAccess.allowed(session) else { return "Your role can no longer export contacts, so the file was discarded." }
        return nil
    }

    /// The caller's name as a last path component, with an extension of letters and digits only.
    static func safeName(_ raw: String) -> String {
        let name = Multipart.safeFilename(raw, fallback: "export")
        let ext = (name as NSString).pathExtension
        let plain = ext.count <= 8 && ext.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
        return plain ? name : (name as NSString).deletingPathExtension
    }
}

private struct WorkspaceExportFile: Equatable {
    let id = UUID()
    let url: URL
    let bytes: Int64
    /// What the server said the file holds; nil when it did not say or said it unreadably.
    let rows: Int?
}

private struct WorkspaceExportSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let request: WorkspaceExportRequest
    @State private var runner = TransferRunner()
    @State private var file: WorkspaceExportFile?
    /// The file the open picker was shown for; only its answer settles anything.
    @State private var presented: WorkspaceExportFile?
    @State private var moving = false
    @State private var started = false
    @State private var saved = false
    /// The tap's binding with the sign-in the first run read, so "Try again" never runs under a newer one.
    @State private var bound: TransferBinding?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if runner.running {
                        TransferProgressRow(runner: runner)
                    } else if let file {
                        WorkspaceRow(request.filename, TransferFormat.bytes(file.bytes), symbol: "doc")
                        if request.contacts { WorkspaceExportRowCount(rows: file.rows, chosen: request.chosenIDs) }
                        Button("Save to Files", systemImage: "folder") { save(file) }
                            .frame(minHeight: 44)
                            .disabled(moving)
                    } else if saved {
                        Label("Saved to Files", systemImage: "checkmark.circle").foregroundStyle(WTheme.positive)
                    } else if started {
                        Button("Try again", systemImage: "arrow.clockwise") { start() }
                            .frame(minHeight: 44)
                    }
                } footer: {
                    Text(saved ? "The copy on this device was removed." :
                        "The file stays on this device only until you save it or close this sheet.")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(saved ? "Done" : "Close") { dismiss() }
                }
            }
        }
        .fileMover(isPresented: $moving, file: presented?.url) { [shown = presented] result in
            finishMove(result, of: shown)
        } onCancellation: { [shown = presented] in
            // The member can still save it from this sheet; the copy goes when the sheet closes.
            if presented == shown { presented = nil }
        }
        .interactiveDismissDisabled(runner.running || moving)
        .transferRunner(runner)
        .task {
            guard !started else { return }
            TransferScratch.purge(olderThan: 6 * 3600)
            start()
        }
        // A file fetched for a member or workspace that is no longer open is not offered to the next one.
        .onChange(of: env.session.currentOrgID) { close() }
        .onChange(of: env.session.user?.id) { close() }
        // A contacts file is never kept or offered once the role, scope or contacts access behind it changed.
        .onChange(of: env.session.shellIdentity) { if request.refusal(env.session) != nil { close() } }
        .onDisappear { discard() }
        .presentationDetents([.medium, .large])
    }

    /// One run at a time (`TransferRunner.start` refuses a second), only for the tap's member, workspace, server and sign-in.
    private func start() {
        guard file == nil, !runner.running, !saved else { return }
        if let refusal = request.refusal(env.session) {
            runner.error = refusal
            return
        }
        started = true
        // Attached here too: the runner's own modifier may not have appeared before this first start.
        runner.session = env.session
        let request = request
        let api = env.api
        runner.start("Preparing the file", binding: bound ?? request.binding) { runner in
            // Also checked on a fresh-sign-in retry, which runs this again without `start`.
            if let refusal = request.refusal(env.session) { throw WorkspaceIssue(refusal) }
            bound = runner.binding
            let path = request.path, body = request.body, progress = runner.progress
            let query: [String: String?] = request.query.mapValues { Optional($0) }
            let downloaded = try await api.downloadFile(path, query: query, body: body, progress: progress)
            do {
                try await runner.ensureCurrent()
                if let refusal = request.refusal(env.session) { throw WorkspaceIssue(refusal) }
                let named = downloaded.url.deletingLastPathComponent().appending(path: request.filename)
                if named != downloaded.url { try FileManager.default.moveItem(at: downloaded.url, to: named) }
                file = WorkspaceExportFile(url: named, bytes: downloaded.bytes, rows: downloaded.totalRows)
            } catch {
                TransferScratch.remove(downloaded.url)
                throw error
            }
        }
    }

    private func save(_ file: WorkspaceExportFile) {
        if request.refusal(env.session) != nil {
            close()
            return
        }
        guard !moving, FileManager.default.fileExists(atPath: file.url.path) else {
            if !moving { lost() }
            return
        }
        presented = file
        moving = true
    }

    /// Only the file the picker was opened for is settled; a moved file leaves its empty scratch folder behind.
    private func finishMove(_ result: Result<URL, Error>, of moved: WorkspaceExportFile?) {
        guard let moved, moved == presented else { return }
        presented = nil
        switch result {
        case .success:
            TransferScratch.remove(moved.url)
            if file == moved {
                file = nil
                saved = true
            }
        case .failure(let error):
            guard file == moved else { return }
            runner.error = error.localizedDescription
            if !FileManager.default.fileExists(atPath: moved.url.path) { lost() }
        }
    }

    /// The scratch copy went away (cleared by the system or a purge); a new run fetches it again.
    private func lost() {
        if let file { TransferScratch.remove(file.url) }
        file = nil
        if runner.error == nil { runner.error = "The file on this device is gone. Tap Try again to fetch it once more." }
    }

    private func discard() {
        runner.abandon()
        moving = false
        presented = nil
        if let file { TransferScratch.remove(file.url) }
        file = nil
    }

    private func close() {
        discard()
        dismiss()
    }
}

/// How many contacts the server said the file holds, read from `X-Total-Rows` and never from the file itself.
private struct WorkspaceExportRowCount: View {
    let rows: Int?
    /// Ids named by an explicit export, when it named them.
    let chosen: Int?

    var body: some View {
        if let rows {
            LabeledContent("Contacts in the file", value: rows.formatted())
            if rows >= ContactExportWire.maxRows {
                Label("This file reached the \(ContactExportWire.maxRows.formatted())-contact limit, so some matching contacts might not fit. Narrow the search and export the rest separately to be sure.",
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
            }
            if let chosen, rows < chosen {
                Text("You chose \(chosen.formatted()); the file holds \(rows.formatted()). The others may have been deleted or are no longer in this workspace.")
                    .font(.footnote).foregroundStyle(WTheme.inkSecondary)
            }
        } else {
            Label("Warmbly didn't confirm how many contacts the file holds. Open it to check before relying on it.", systemImage: "questionmark.circle")
                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
        }
    }
}

import CryptoKit
import SwiftUI

/// The member, workspace, server and API sign-in one transfer acts for, fixed when the member chose it.
struct TransferBinding: Equatable, Sendable {
    var owner: WorkspaceOwner
    var origin: String
    /// Read once at the first run (`APIClient.identity`), then kept for a fresh-sign-in retry.
    var identity: Int?
}

/// Runs one long transfer at a time, bound to its member, workspace, server and sign-in, keeping Cancel reachable.
@MainActor @Observable
final class TransferRunner {
    typealias Operation = @MainActor (TransferRunner) async throws -> Void

    private(set) var running = false
    private(set) var fraction: Double?
    private(set) var stage = ""
    var error: String?
    var reauth = false
    /// Attached by `.transferRunner`; supplies the member, workspace and API a run is bound to.
    @ObservationIgnored weak var session: SessionStore?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var pending: (operation: Operation, binding: TransferBinding, stage: String)?
    /// Which run owns the state; an abandoned run changes nothing when it ends.
    @ObservationIgnored private var runID = 0
    /// What the current run acts for, with its sign-in once read.
    private(set) var binding: TransferBinding?

    /// The member and workspace the current run acts for.
    var owner: WorkspaceOwner? { binding?.owner }

    @TaskLocal private static var run: Int?

    /// The member and workspace open now, or nil when none is, or `org` is not the open one.
    private func currentOwner(in org: String?) -> WorkspaceOwner? {
        guard let session, session.phase == .ready, !session.isSwitchingOrganization,
              let userID = session.user?.id, let open = session.currentOrgID, org == nil || org == open else { return nil }
        return WorkspaceOwner(userID: userID, orgID: open)
    }

    /// What a transfer chosen now in `org` is bound to; capture it where the member chooses, not in a later callback.
    func bindingNow(in org: String?) -> TransferBinding? {
        currentOwner(in: org).map { TransferBinding(owner: $0, origin: APIClient.originKey()) }
    }

    /// True when `binding` is still the member, workspace and server open now (the sign-in is checked by `ensureCurrent`).
    func stillOpen(_ binding: TransferBinding) -> Bool {
        binding.owner == currentOwner(in: binding.owner.orgID) && binding.origin == APIClient.originKey()
    }

    func start(_ stage: String, in org: String?, _ operation: @escaping Operation) {
        guard !running else { return }
        guard let binding = bindingNow(in: org) else {
            clearPending()
            error = RequestScopeError.workspaceChanged.localizedDescription
            return
        }
        start(stage, binding: binding, operation)
    }

    /// Runs for the binding the member chose, refused when it is no longer what is open.
    func start(_ stage: String, binding: TransferBinding, _ operation: @escaping Operation) {
        guard !running else { return }
        // A fresh-sign-in request left by an earlier run is never inherited by this one.
        clearPending()
        guard stillOpen(binding) else {
            error = binding.origin == APIClient.originKey()
                ? RequestScopeError.workspaceChanged.localizedDescription
                : RequestScopeError.serverChanged.localizedDescription
            return
        }
        launch(stage, binding: binding, operation)
    }

    private func clearPending() {
        pending = nil
        reauth = false
    }

    private func launch(_ stage: String, binding: TransferBinding, _ operation: @escaping Operation) {
        runID += 1
        let id = runID
        running = true
        fraction = nil
        self.stage = stage
        self.binding = binding
        error = nil
        let api = session?.api
        task = Task {
            defer {
                if id == runID {
                    running = false
                    fraction = nil
                    task = nil
                    self.binding = nil
                }
            }
            var bound = binding
            do {
                let identity = await api?.identity
                try Task.checkCancellation()
                guard id == runID else { return }
                if bound.identity == nil { bound.identity = identity }
                guard bound.identity == identity, stillOpen(bound) else {
                    self.error = "Your sign-in or workspace changed, so nothing was done. Try again if you still want to."
                    return
                }
                self.binding = bound
                let fixed = bound
                try await Self.$run.withValue(id) {
                    try await WorkspaceContext.$identity.withValue(fixed.identity) {
                        try await WorkspaceContext.$owner.withValue(fixed.owner) { try await operation(self) }
                    }
                }
            } catch let failure as APIError where failure.code == "reauth_required" {
                guard id == runID, !Task.isCancelled else { return }
                pending = (operation, bound, stage)
                reauth = true
            } catch is CancellationError {
                return
            } catch RequestScopeError.signedOut {
                return
            } catch {
                guard id == runID, !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    /// Throws unless this run's scope is still current; call after each await before touching state.
    func ensureCurrent() async throws {
        try Task.checkCancellation()
        let id = Self.run ?? runID
        guard id == runID, let bound = binding else { throw CancellationError() }
        let identity = await session?.api.identity
        try Task.checkCancellation()
        guard id == runID else { throw CancellationError() }
        guard let session, session.phase == .ready, session.user?.id == bound.owner.userID else {
            throw RequestScopeError.signedOut
        }
        guard bound.origin == APIClient.originKey() else { throw RequestScopeError.serverChanged }
        guard bound.identity == nil || bound.identity == identity else { throw RequestScopeError.signedOut }
        guard session.currentOrgID == bound.owner.orgID, !session.isSwitchingOrganization else {
            throw RequestScopeError.workspaceChanged
        }
    }

    /// Changes the label of the run calling it; a step from an ended run changes nothing.
    func setStage(_ text: String) {
        guard running, Self.run == nil || Self.run == runID else { return }
        stage = text
        fraction = nil
    }

    /// A progress callback safe to hand to the network layer; a late tick from an ended run is dropped.
    var progress: @Sendable (Double) -> Void { progress(then: nil) }

    /// As `progress`, and once every byte is sent shows `next` while the server works, for this run only.
    func progress(then next: String?) -> @Sendable (Double) -> Void {
        let target = self
        let id = runID
        return { value in
            Task { @MainActor in
                guard target.runID == id, target.running else { return }
                if value >= 1, let next {
                    target.stage = next
                    target.fraction = nil
                } else {
                    target.fraction = value
                }
            }
        }
    }

    func cancel() { task?.cancel() }

    /// Runs the operation that asked for a fresh sign-in again, only for the member, workspace, server and sign-in it started under.
    func retry(in org: String?) {
        guard let work = pending else { return }
        pending = nil
        guard !running, work.binding.owner == currentOwner(in: org), work.binding.origin == APIClient.originKey() else {
            error = "The workspace changed, so nothing was done. Try again here if you still want to."
            return
        }
        launch(work.stage, binding: work.binding, work.operation)
    }

    func dropPending() {
        guard !reauth else { return }
        pending = nil
    }

    /// Stops everything, as when the member or workspace changes underneath a transfer.
    func abandon() {
        task?.cancel()
        task = nil
        clearPending()
        runID += 1
        guard running else { return }
        running = false
        fraction = nil
        binding = nil
    }
}

extension View {
    func transferRunner(_ runner: TransferRunner) -> some View {
        modifier(TransferRunnerModifier(runner: runner))
    }
}

private struct TransferRunnerModifier: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Bindable var runner: TransferRunner

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $runner.reauth, onDismiss: runner.dropPending) {
                ReauthSheet(reason: "This needs a recent sign-in.", actionTitle: "Confirm and continue") {
                    runner.retry(in: env.session.currentOrgID)
                }
            }
            .onAppear { runner.session = env.session }
            .onChange(of: env.session.currentOrgID) { runner.abandon() }
            .onChange(of: env.session.user?.id) { runner.abandon() }
            .onDisappear { runner.abandon() }
            .alert("Couldn't finish", isPresented: Binding(
                get: { runner.error != nil },
                set: { if !$0 { runner.error = nil } }
            )) {
                Button("OK") {}
            } message: { Text(runner.error ?? "") }
    }
}

/// The live state of a running transfer, with a way to stop it.
struct TransferProgressRow: View {
    let runner: TransferRunner

    var body: some View {
        if runner.running {
            VStack(alignment: .leading, spacing: 8) {
                if let fraction = runner.fraction {
                    ProgressView(value: fraction) {
                        Text(runner.stage).font(.subheadline)
                    } currentValueLabel: {
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                    }
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(runner.stage).font(.subheadline).foregroundStyle(WTheme.inkSecondary)
                    }
                }
                Button("Cancel", role: .cancel) { runner.cancel() }
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
            }
            .padding(.vertical, 4)
        }
    }
}

// MARK: - Formatting

enum TransferFormat {
    static func bytes(_ value: Int64?) -> String {
        guard let value, value > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func date(_ raw: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    static func when(_ raw: String) -> String {
        guard let date = date(raw) else { return "" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func expiry(_ raw: String) -> String {
        guard let date = date(raw) else { return "" }
        let seconds = date.timeIntervalSinceNow
        if seconds <= 0 { return "Expired" }
        let hours = Int((seconds / 3600).rounded())
        return hours < 24 ? "Expires in \(max(1, hours))h" : "Expires in \(Int((Double(hours) / 24).rounded()))d"
    }

    static func count(_ value: Int) -> String { value.formatted() }
}

extension Dictionary where Key == String, Value == WorkspaceValue {
    /// Sums a per-table count map.
    func transferTotal(_ key: String) -> Int {
        object(key).values.reduce(0) { $0 + (Int($1.text) ?? 0) }
    }

    var int64Bytes: Int64? { Int64(text("archive_bytes")) }

    var transferActive: Bool { ["queued", "running"].contains(text("status")) }
}

/// A job's status as a small coloured label.
struct TransferStatusLabel: View {
    let status: String
    var label: String?

    private var tint: Color {
        switch status {
        case "completed": WTheme.positive
        case "failed": WTheme.negative
        case "expired", "canceled": WTheme.paused
        case "ready": WTheme.warning
        default: WTheme.accentDeep
        }
    }

    var body: some View {
        Text(label ?? status.workspaceLabel)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

// MARK: - Data groups

/// The archive group catalog the server describes, with its dependency closure.
struct ArchiveGroup: Identifiable, Hashable {
    let id: String
    let label: String
    let detail: String
    let required: Bool
    let heavy: Bool
    let requires: [String]

    init(_ row: WorkspaceDocument) {
        id = row.text("key")
        label = row.text("label", row.text("key").workspaceLabel)
        detail = row.text("description")
        required = row.flag("required")
        heavy = row.flag("heavy")
        requires = row.strings("requires")
    }

    /// Mirrors the server's NormalizeGroups: required groups always, plus everything a pick depends on.
    static func expand(_ selected: Set<String>, _ catalog: [ArchiveGroup]) -> Set<String> {
        let byKey = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var out = Set(catalog.filter(\.required).map(\.id))
        var queue = Array(selected)
        while let key = queue.popLast() {
            guard !out.contains(key), let group = byKey[key] else { continue }
            out.insert(key)
            queue.append(contentsOf: group.requires)
        }
        return out
    }

    static func dependents(of key: String, _ selected: Set<String>, _ catalog: [ArchiveGroup]) -> [ArchiveGroup] {
        catalog.filter { selected.contains($0.id) && $0.requires.contains(key) }
    }
}

/// The checklist shared by export and import: a locked row says why it is locked.
struct ArchiveGroupPicker: View {
    let groups: [ArchiveGroup]
    let catalog: [ArchiveGroup]
    @Binding var selected: Set<String>

    var body: some View {
        if groups.isEmpty {
            Text("No data groups to choose from.").foregroundStyle(.secondary)
        }
        ForEach(groups) { group in
            let pinnedBy = ArchiveGroup.dependents(of: group.id, selected, catalog)
            let locked = group.required || !pinnedBy.isEmpty
            Toggle(isOn: Binding(
                get: { group.required || selected.contains(group.id) },
                set: { on in
                    var next = selected
                    if on { next.insert(group.id) } else { next.remove(group.id) }
                    selected = ArchiveGroup.expand(next, catalog)
                }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(group.label)
                        if group.heavy { badge("Large", WTheme.warning) }
                        if group.required { badge("Always", WTheme.paused) }
                    }
                    if !group.detail.isEmpty {
                        Text(group.detail).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                    }
                    if !group.required, !pinnedBy.isEmpty {
                        Text("Needed by \(pinnedBy.map(\.label).joined(separator: ", "))")
                            .font(.footnote).foregroundStyle(WTheme.accentDeep)
                    }
                }
            }
            .disabled(locked)
        }
    }

    private func badge(_ text: String, _ tint: Color) -> some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }
}

// MARK: - Typed confirmation

/// A destructive step that the member confirms by typing a word, not by a reflex tap.
struct TypedConfirmSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let message: String
    let word: String
    let action: String
    let confirm: () -> Void
    @State private var typed = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(message)
                } footer: {
                    Text("Type \(word) to confirm.")
                }
                Section {
                    TextField(word, text: $typed)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Type \(word) to confirm")
                }
                Section {
                    Button(action, role: .destructive) {
                        dismiss()
                        confirm()
                    }
                    .disabled(typed.trimmedField.lowercased() != word.lowercased())
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Reviewed file snapshot

/// A private, hashed copy of a picked file in protected scratch, so uploads match exactly what was checked.
struct TransferSnapshot: Equatable, Sendable {
    let url: URL
    /// The picked file's own name, sent as the upload's file name.
    let filename: String
    let bytes: Int64
    let sha256: String

    enum Failure: LocalizedError {
        case tooLarge(Int64)
        case empty
        case changed
        case noSpace

        var errorDescription: String? {
            switch self {
            case .tooLarge(let cap): "This file is larger than the \(ByteCountFormatter.string(fromByteCount: cap, countStyle: .file)) an archive can be."
            case .empty: "This file is empty."
            case .changed: "The checked copy of this archive is gone or no longer matches. Choose the file and check it again."
            case .noSpace: "There isn't enough free space on this device to prepare the archive. Free some space and try again."
            }
        }
    }

    /// Copies `source` in chunks off the main actor, holding its security scope only while it reads.
    static func capture(_ source: URL, limit: Int64) async throws -> TransferSnapshot {
        let work = Task.detached(priority: .userInitiated) { try copy(source, limit: limit) }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private static func copy(_ source: URL, limit: Int64) throws -> TransferSnapshot {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let name = Multipart.safeFilename(source.lastPathComponent, fallback: "archive.zip")
        let target = try TransferScratch.newFile(named: "archive")
        do {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            let out = try FileHandle(forWritingTo: target)
            var hasher = SHA256()
            var total: Int64 = 0
            do {
                defer { try? out.close() }
                while true {
                    try Task.checkCancellation()
                    guard let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty else { break }
                    total += Int64(chunk.count)
                    guard total <= limit else { throw Failure.tooLarge(limit) }
                    hasher.update(data: chunk)
                    try out.write(contentsOf: chunk)
                }
                try out.synchronize()
            }
            guard total > 0 else { throw Failure.empty }
            // Read-only from here: nothing in the app rewrites the reviewed bytes.
            try FileManager.default.setAttributes([.posixPermissions: 0o400, .protectionKey: FileProtectionType.complete],
                                                  ofItemAtPath: target.path)
            return TransferSnapshot(url: target, filename: name, bytes: total,
                                    sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined())
        } catch {
            TransferScratch.remove(target)
            let ns = error as NSError
            let full = (ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileWriteOutOfSpace.rawValue)
                || ([ns] + ns.underlyingErrors.map { $0 as NSError }).contains { $0.domain == NSPOSIXErrorDomain && $0.code == Int(ENOSPC) }
            if full { throw Failure.noSpace }
            throw error
        }
    }

    /// Re-hashes the copy; throws `changed` unless it is still exactly what was checked.
    func verify() async throws {
        keepAlive()
        let url = url, bytes = bytes, expected = sha256
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        guard size == bytes else { throw Failure.changed }
        let digest: String
        do {
            let work = Task.detached(priority: .userInitiated) { try await ArchiveDigest.sha256(url) }
            digest = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.changed
        }
        guard digest == expected else { throw Failure.changed }
    }

    /// Marks the copy as in use, so the stale-scratch purge leaves it alone while the screen holds it.
    func keepAlive() {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.deletingLastPathComponent().path)
    }

    func discard() { TransferScratch.remove(url) }

    var upload: APIClient.UploadFileURL {
        .init(field: "file", filename: filename, mimeType: "application/zip", url: url)
    }
}

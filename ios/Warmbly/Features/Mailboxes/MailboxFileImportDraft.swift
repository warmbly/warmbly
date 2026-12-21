import CryptoKit
import Foundation
import SwiftUI

/// What a column of an import file can mean, as `models.MailboxImportField` names it.
struct MailboxImportField: Hashable, Sendable, Identifiable {
    let id: String
    let label: String

    static let ignore = "ignore"
    /// Fields whose values never leave the server in a preview.
    static let secrets: Set<String> = ["password", "app_password", "smtp_password", "imap_password"]

    var isSecret: Bool { Self.secrets.contains(id) }
    /// The server keeps one column per field, so only Ignore repeats.
    var repeatable: Bool { id == Self.ignore }

    /// A heading in the field picker and the fields under it.
    struct FieldGroup: Sendable, Identifiable {
        let title: String
        let fields: [MailboxImportField]
        var id: String { title }

        init(_ title: String, _ fields: [MailboxImportField]) {
            self.title = title
            self.fields = fields
        }
    }

    /// Every field the server accepts, in the dashboard's groups.
    static let groups: [FieldGroup] = [
        FieldGroup("Identity", [.init(id: "email", label: "Email address"), .init(id: "name", label: "Full name"),
                      .init(id: "first_name", label: "First name"), .init(id: "last_name", label: "Last name")]),
        FieldGroup("Sign-in", [.init(id: "password", label: "Password"), .init(id: "app_password", label: "App password"),
                     .init(id: "username", label: "Username (both)"), .init(id: "smtp_username", label: "SMTP username"),
                     .init(id: "smtp_password", label: "SMTP password"), .init(id: "imap_username", label: "IMAP username"),
                     .init(id: "imap_password", label: "IMAP password")]),
        FieldGroup("Servers", [.init(id: "smtp_host", label: "SMTP host"), .init(id: "smtp_port", label: "SMTP port"),
                     .init(id: "smtp_security", label: "SMTP security"), .init(id: "imap_host", label: "IMAP host"),
                     .init(id: "imap_port", label: "IMAP port"), .init(id: "imap_security", label: "IMAP security")]),
        FieldGroup("Sending", [.init(id: "daily_limit", label: "Daily limit"), .init(id: "min_wait", label: "Seconds between sends"),
                     .init(id: "reply_to", label: "Reply-to"), .init(id: "signature", label: "Signature"),
                     .init(id: "timezone", label: "Timezone")]),
        FieldGroup("Warmup", [.init(id: "warmup", label: "Warmup on or off"), .init(id: "warmup_start", label: "Warmup start"),
                    .init(id: "warmup_max", label: "Warmup maximum"), .init(id: "warmup_increase", label: "Warmup daily increase"),
                    .init(id: "warmup_reply_rate", label: "Warmup reply rate")]),
        FieldGroup("Other", [.init(id: "tags", label: "Tags")]),
        FieldGroup("Leave out", [.init(id: ignore, label: "Don't import")]),
    ]

    static let all: [MailboxImportField] = groups.flatMap(\.fields)

    static func title(for id: String) -> String {
        all.first { $0.id == id }?.label ?? id
    }

    /// Where the server's reading of a column came from, or nil when it needs no tag.
    static func sourceLabel(_ source: String?, vendor: String?) -> String? {
        switch source {
        case "saved": "Saved"
        case "vendor": vendor ?? "Vendor"
        case "alias": "Detected"
        case "shape", "jev": "Suggested"
        case "user": "Your choice"
        default: nil
        }
    }
}

/// Picks a tracking host and a root redirect per sending domain; filled by the domain choices step.
struct MailboxImportDomainChoices: Equatable, Sendable {
    var trackingDomains: [String: String] = [:]
    var redirects: [String: String] = [:]
}

/// How an import treats a mailbox that is already connected.
enum MailboxImportExisting: String, Sendable, CaseIterable {
    case update, skip
}

/// What may be shown of a file without echoing a value that could be a password.
enum MailboxImportPrivacy {
    /// A quoted value in a row problem becomes "this value", so the reason stays and the cell doesn't.
    static func problem(_ text: String) -> String {
        text.replacingOccurrences(of: #""(?:[^"\\]|\\.)*""#, with: "this value", options: .regularExpression)
    }

    static func columnName(_ index: Int) -> String { "Column \(index + 1)" }
}

/// One file or pasted-list import, owned by one member and workspace; every input is forgotten when either changes.
@MainActor @Observable
final class MailboxFileImportDraft {
    /// The inputs a preview answered; a start needs the preview for exactly the current ones.
    struct Key: Equatable, Sendable {
        var input: Int
        var mapping: [String: String]?
        var header: Bool?
        var password: String
    }

    /// The member, workspace, server and sign-in a draft belongs to.
    struct Scope: Equatable, Sendable {
        var owner: WorkspaceOwner
        var origin: String
        var identity: Int
    }

    /// Exactly what one confirmed import sends, and who confirmed it where.
    struct Submission: Sendable {
        let owner: WorkspaceOwner
        let origin: String
        let identity: Int
        let key: Key
        let fields: [String: String]
        let file: APIClient.UploadFile?
        let warmup: MailboxImportWarmup
    }

    private(set) var file: APIClient.UploadFile?
    private(set) var pasted = ""
    private(set) var preview: MailboxImportPreview?
    private(set) var previewKey: Key?
    private(set) var previewing = false
    private(set) var previewError: String?
    /// The column mapping on screen, keyed by the column index as a string.
    private(set) var mapping: [String: String] = [:]
    /// The member chose columns, so the mapping travels instead of the server's suggestion.
    private(set) var mappingTouched = false
    /// Nil lets the server decide whether the first row is a header.
    private(set) var headerChoice: Bool?
    /// Columns that were ever secret for this input; they stay masked whatever they are mapped to later.
    private(set) var secretColumns: Set<Int> = []
    var sharedPassword = ""
    var existing = MailboxImportExisting.update
    var saveMapping = true
    var domainChoices = MailboxImportDomainChoices()
    private(set) var sending = false
    /// A start whose answer was lost; it may have run, so nothing starts again without a check.
    private(set) var outcomeUnknown = false
    private(set) var scope: Scope?
    var owner: WorkspaceOwner? { scope?.owner }

    /// The last start in this app session that may have run unseen, so a reopened flow still asks before another.
    private static var unresolved: Scope?

    private var inputVersion = 0
    private var generation = 0

    // MARK: Input

    var hasInput: Bool { file != nil || !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func setFile(_ upload: APIClient.UploadFile?) {
        file = upload
        if upload != nil { pasted = "" }
        inputChanged()
    }

    func setPasted(_ text: String) {
        guard text != pasted else { return }
        pasted = text
        inputChanged()
    }

    private func inputChanged() {
        inputVersion += 1
        generation += 1
        preview = nil
        previewKey = nil
        previewing = false
        previewError = nil
        mapping = [:]
        mappingTouched = false
        headerChoice = nil
        secretColumns = []
        sharedPassword = ""
        saveMapping = true
        domainChoices = MailboxImportDomainChoices()
    }

    // MARK: Columns

    /// The preview's header choice, or the member's pending one.
    var hasHeader: Bool { headerChoice ?? preview?.hasHeader ?? true }

    /// A header change re-reads the list with the server's own suggestions; no earlier mapping carries over.
    func setHeader(_ value: Bool) {
        guard value != hasHeader else { return }
        headerChoice = value
        mapping = [:]
        mappingTouched = false
        generation += 1
        preview = nil
        previewKey = nil
        previewError = nil
    }

    /// Replaces the mapping with one the member applied from the columns editor.
    func applyMapping(_ next: [String: String]) {
        guard next != mapping else { return }
        mapping = next
        mappingTouched = true
        for (key, field) in next where MailboxImportField.secrets.contains(field) {
            if let index = Int(key) { secretColumns.insert(index) }
        }
        if mapsPassword { sharedPassword = "" }
    }

    func isSecret(_ column: MailboxImportPreview.Column) -> Bool {
        secretColumns.contains(column.index) || column.secret == true
            || MailboxImportField.secrets.contains(mapping[String(column.index)] ?? "")
    }

    /// The column's name, unless it might be a value: a header row read from data can hold a password.
    func columnLabel(_ column: MailboxImportPreview.Column) -> String {
        guard hasHeader, !isSecret(column), let header = column.header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else {
            return MailboxImportPrivacy.columnName(column.index)
        }
        return header
    }

    /// Up to three values to recognize a column by; a secret column shows none.
    func sampleText(_ column: MailboxImportPreview.Column) -> String? {
        guard !isSecret(column) else { return nil }
        let values = (column.samples ?? []).filter { !$0.isEmpty }.prefix(3)
        return values.isEmpty ? nil : values.joined(separator: ", ")
    }

    var mapsPassword: Bool { mapping.values.contains { MailboxImportField.secrets.contains($0) } }
    var mapsEmail: Bool { mapping.values.contains("email") }

    /// The email column was once secret, so addresses, domains and their problems could echo a password.
    var emailColumnRisky: Bool {
        mapping.contains { $0.value == "email" && secretColumns.contains(Int($0.key) ?? -1) }
    }

    // MARK: Preview

    var currentKey: Key {
        Key(input: inputVersion, mapping: mappingTouched ? mapping : nil, header: headerChoice,
            password: mapsPassword ? "" : Self.digest(sharedPassword))
    }

    /// The preview on screen answers exactly the inputs on screen.
    var isFresh: Bool { preview != nil && previewKey == currentKey && !previewing }

    /// Reads the list for the current inputs. A late answer, one for other inputs or another workspace is dropped.
    func runPreview(_ api: APIClient, owner current: WorkspaceOwner?) async {
        guard hasInput, let current, let bound = scope, current == bound.owner else { return }
        generation += 1
        let ticket = generation
        let key = currentKey
        let fields = previewFields(key)
        let upload = file
        previewing = true
        previewError = nil
        do {
            // Bound to the draft's sign-in and server too, so a preview never reads the list under another.
            let result: MailboxImportPreview = try await WorkspaceContext.$identity.withValue(bound.identity) {
                try await WorkspaceContext.$origin.withValue(bound.origin) {
                    try await WorkspaceContext.$owner.withValue(current) {
                        try await api.postMultipart("emails/imports/preview", fields: fields, file: upload)
                    }
                }
            }
            guard ticket == generation, key == currentKey, scope == bound else { return }
            adopt(result, for: key)
        } catch {
            guard ticket == generation, key == currentKey, scope == bound else { return }
            previewing = false
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            previewError = (error as? APIError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func adopt(_ result: MailboxImportPreview, for key: Key) {
        for column in result.columns ?? [] where column.secret == true || MailboxImportField.secrets.contains(column.field ?? "") {
            secretColumns.insert(column.index)
        }
        preview = result
        let echoed = result.mapping ?? Dictionary((result.columns ?? []).map { (String($0.index), $0.field ?? MailboxImportField.ignore) }, uniquingKeysWith: { first, _ in first })
        if !mappingTouched { mapping = echoed }
        if headerChoice == nil { headerChoice = result.hasHeader }
        if mapsPassword { sharedPassword = "" }
        // The server's own header reading is the same input made explicit.
        previewKey = currentKey
        previewing = false
        previewError = nil
    }

    private func previewFields(_ key: Key) -> [String: String] {
        var fields: [String: String] = [:]
        if file == nil { fields["text"] = pasted }
        if let mapping = key.mapping { fields["mapping"] = Self.json(mapping) }
        let options = FileImportOptions(hasHeader: key.header, sharedPassword: mapsPassword || sharedPassword.isEmpty ? nil : sharedPassword)
        fields["options"] = Self.json(options)
        return fields
    }

    // MARK: Counts

    var newCount: Int { preview.map { $0.summary.ready + $0.summary.needsSignin } ?? 0 }
    var existingCount: Int { preview?.summary.existing ?? 0 }
    var updateCount: Int { existing == .update ? existingCount : 0 }
    var unusableCount: Int { preview.map { $0.summary.invalid + $0.summary.duplicate } ?? 0 }

    /// The allowance is a real cap with no room, so new rows can't connect.
    var allowanceFull: Bool {
        guard let a = preview?.allowance, a.allowance != nil else { return false }
        return (a.remaining ?? 0) <= 0
    }

    /// Why the import can't start yet, or nil.
    var blocker: String? {
        guard let preview else { return previewError ?? "Reading the list." }
        if !isFresh { return previewing ? "Checking the list again." : (previewError ?? "The list changed. Checking it again.") }
        if !mapsEmail { return "Choose which column holds the email addresses." }
        if !mapsPassword && sharedPassword.isEmpty && preview.summary.ready == 0 && newCount + updateCount > 0 {
            return "Choose a password column, or enter one password for every mailbox."
        }
        if newCount + updateCount == 0 {
            return existingCount > 0 ? "Every address is already here. Choose Update, or use a list with new addresses." : "No row is ready. Fix the rows below or change the columns."
        }
        if allowanceFull && updateCount == 0 { return "The workspace's mailbox allowance is full, so no new mailbox can connect." }
        return nil
    }

    // MARK: Start

    /// The confirmed import for exactly the reviewed preview, or nil when the preview isn't current.
    func submission(owner current: WorkspaceOwner, warmup: MailboxImportWarmup) -> Submission? {
        guard isFresh, let scope, current == scope.owner, let preview, !sending else { return nil }
        let reviewed = preview.mapping ?? mapping
        var fields: [String: String] = [:]
        if file == nil { fields["text"] = pasted }
        fields["mapping"] = Self.json(reviewed)
        let header = preview.hasHeader ?? hasHeader
        var options = MailboxFileImportOptions(
            hasHeader: header,
            sharedPassword: mapsPassword || sharedPassword.isEmpty ? nil : sharedPassword,
            onExisting: existing.rawValue,
            saveMapping: header ? saveMapping : false,
            settings: warmup.isEmpty ? nil : warmup
        )
        options.trackingDomains = domainChoices.trackingDomains.isEmpty ? nil : domainChoices.trackingDomains
        options.redirects = domainChoices.redirects.isEmpty ? nil : domainChoices.redirects
        fields["options"] = Self.json(options)
        return Submission(owner: current, origin: scope.origin, identity: scope.identity, key: currentKey, fields: fields, file: file, warmup: warmup)
    }

    /// Refused before anything went out: the sign-in, server or workspace is no longer the one confirmed.
    struct NotSent: LocalizedError {
        var errorDescription: String? { "Your sign-in, server or workspace changed since you confirmed this, so nothing was sent. Review it again here." }
    }

    /// A 2xx without a readable import; it may have started.
    struct NoJob: LocalizedError {
        var errorDescription: String? { "The server's answer didn't name the import." }
    }

    /// Sends one confirmed import. Creating one is not replayable, so a lost answer is never sent again here.
    func send(_ submission: Submission, api: APIClient) async throws -> MailboxImportJob {
        guard !sending else { throw CancellationError() }
        // An earlier start may be running; only the member's explicit choice clears this.
        guard !outcomeUnknown else { throw MailboxImportIntent.Unsettled() }
        let target = Scope(owner: submission.owner, origin: submission.origin, identity: submission.identity)
        sending = true
        defer { sending = false }
        try Task.checkCancellation()
        let identity = await api.identity
        guard identity == target.identity, APIClient.originKey() == target.origin, scope == target else { throw NotSent() }
        do {
            let job: MailboxImportJob = try await WorkspaceContext.$identity.withValue(target.identity) {
                try await WorkspaceContext.$origin.withValue(target.origin) {
                    try await WorkspaceContext.$owner.withValue(target.owner) {
                        try await api.postMultipart("emails/imports", fields: submission.fields, file: submission.file, timeout: 120)
                    }
                }
            }
            guard !job.id.trimmingCharacters(in: .whitespaces).isEmpty else { throw NoJob() }
            return job
        } catch {
            if Self.mayHaveStarted(error) {
                Self.unresolved = target
                if scope == target { outcomeUnknown = true }
            }
            throw error
        }
    }

    /// Whether a failed start may have run; only a refusal before acting is definite (lost, late, timed out or cancelled is not).
    static func mayHaveStarted(_ error: Error) -> Bool {
        if error is NotSent { return false }
        if let scope = error as? RequestScopeError {
            switch scope {
            case .workspaceSwitching, .workspaceUnconfirmed, .workspaceUnavailable, .busy: return false
            case .signedOut, .serverChanged, .workspaceChanged: return true
            }
        }
        if let api = error as? APIError {
            switch api {
            case .notConfigured, .unauthorized, .rateLimited: return false
            case .network, .decoding: return true
            case .server: return MailboxImportIntent.unsettled(api) || MailboxImportIntent.outcomeLost(api)
            }
        }
        return true
    }

    /// The member checked Imports and chose to start again anyway.
    func acknowledgeUnknown() {
        outcomeUnknown = false
        if Self.unresolved == scope { Self.unresolved = nil }
    }

    // MARK: Lifetime

    /// Binds the draft to one member, workspace, server and sign-in, dropping all inputs otherwise; true when something was dropped.
    @discardableResult
    func bind(_ current: WorkspaceOwner?, canImport: Bool, origin: String, identity: Int) -> Bool {
        let next = canImport ? current.map { Scope(owner: $0, origin: origin, identity: identity) } : nil
        let changed = scope != nil && next != scope
        if changed || next == nil {
            discard()
            outcomeUnknown = false
        }
        scope = next
        // An unsettled start from an ended sign-in or another server can never be this one's.
        if let unresolved = Self.unresolved, unresolved.identity != identity || unresolved.origin != origin { Self.unresolved = nil }
        if let next, Self.unresolved == next { outcomeUnknown = true }
        return changed
    }

    /// Forgets every input and choice; a start that may have run stays flagged until the member decides.
    func discard() {
        file = nil
        pasted = ""
        existing = .update
        inputChanged()
    }

    private static func digest(_ secret: String) -> String {
        guard !secret.isEmpty else { return "" }
        return SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func json(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

#if DEBUG
extension MailboxFileImportDraft {
    /// Shows a sample review without a request; nothing in it can be started.
    func debugLoad(_ text: String, preview sample: MailboxImportPreview) {
        setPasted(text)
        preview = sample
        mapping = sample.mapping ?? [:]
        headerChoice = sample.hasHeader
        previewKey = currentKey
    }
}
#endif

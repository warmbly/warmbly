import SwiftUI
import UniformTypeIdentifiers

/// Drill into grouped metrics without squeezing a desktop table onto a phone.
struct WorkspaceBreakdown: View {
    private let record: WorkspaceDocument
    var keys: [String]? = nil
    var hidden: Set<String> = []

    init(record: WorkspaceDocument, keys: [String]? = nil, hidden: Set<String> = []) {
        self.record = WorkspaceRedaction.clean(record)
        self.keys = keys
        self.hidden = hidden
    }

    private var visibleKeys: [String] {
        (keys ?? record.keys.sorted()).filter { key in
            guard let value = record[key], !hidden.contains(key), key != "pagination", key != "id", !key.hasSuffix("_id") else { return false }
            return !value.text.isEmpty || !value.items.isEmpty || !value.record.isEmpty
        }
    }

    var body: some View {
        ForEach(visibleKeys, id: \.self) { key in
            if let value = record[key] {
                if !value.record.isEmpty {
                    DisclosureGroup(key.workspaceLabel) {
                        WorkspaceBreakdown(record: value.record, hidden: hidden)
                    }
                } else if !value.records.isEmpty {
                    DisclosureGroup("\(key.workspaceLabel) · \(value.records.count)") {
                        ForEach(Array(value.records.enumerated()), id: \.offset) { index, row in
                            DisclosureGroup(row.reportTitle(index)) {
                                WorkspaceBreakdown(record: row, hidden: hidden)
                            }
                        }
                    }
                } else {
                    WorkspaceFacts(record: record, keys: [key])
                }
            }
        }
    }
}

/// Drops secret-named keys and strips link queries and fragments, so credentials never reach report screens.
enum WorkspaceRedaction {
    private static let sensitive = ["token", "secret", "password", "passwd", "credential", "api_key", "apikey",
                                    "private_key", "signing", "cookie", "access_key",
                                    "authorization", "hash", "salt", "dek", "ciphertext", "sealed", "verification_code"]

    static func isSensitive(_ key: String) -> Bool {
        let key = key.lowercased()
        return sensitive.contains { key.contains($0) } || key == "code" || key.hasSuffix("_code") && key != "country_code"
            && key != "status_code" && key != "currency_code" && key != "language_code" && key != "error_code"
    }

    static func clean(_ record: WorkspaceDocument) -> WorkspaceDocument {
        var out: WorkspaceDocument = [:]
        for (key, value) in record where !isSensitive(key) { out[key] = clean(value) }
        return out
    }

    static func clean(_ value: WorkspaceValue) -> WorkspaceValue {
        switch value {
        case .object(let record): return .object(clean(record))
        case .array(let items): return .array(items.map(clean))
        case .string(let text): return .string(strippedLink(text))
        default: return value
        }
    }

    private static func strippedLink(_ text: String) -> String {
        guard text.hasPrefix("http://") || text.hasPrefix("https://"),
              var parts = URLComponents(string: text), parts.query != nil || parts.fragment != nil || parts.user != nil
        else { return text }
        parts.query = nil
        parts.fragment = nil
        parts.user = nil
        parts.password = nil
        return parts.string ?? text
    }
}

extension Dictionary where Key == String, Value == WorkspaceValue {
    func reportTitle(_ index: Int) -> String {
        firstText(["name", "title", "label", "email", "address", "date", "domain", "provider", "message", "event",
                   "subject", "campaign_name", "account_email", "timezone", "type", "status"], fallback: "Item \(index + 1)")
    }
}

struct WorkspaceUpload: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let path: String
    var fields: [String: String] = [:]
    var field = "file"
    var maxBytes: Int?
    var types: [UTType] = [.data]
    var uploaded: (WorkspaceValue) -> Void
    @State private var choosing = false
    /// The upload as it stood at the tap (endpoint, fields such as a chosen step, member and workspace).
    @State private var chosen: WorkspaceAsk<Choice>?
    @State private var action = WorkspaceAction()

    private struct Choice {
        let path: String
        let fields: [String: String]
        let field: String
        let maxBytes: Int?
        let uploaded: (WorkspaceValue) -> Void
    }

    var body: some View {
        Button(title, systemImage: "square.and.arrow.up") {
            guard !action.busy, !choosing else { return }
            chosen = WorkspaceAsk(Choice(path: path, fields: fields, field: field, maxBytes: maxBytes, uploaded: uploaded),
                                  message: title, session: env.session)
            choosing = true
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: types) { result in
            // Only the importer this tap opened hands off, and only where it was opened.
            guard let ask = chosen else { return }
            chosen = nil
            guard ask.current(env.session) else {
                action.error = WorkspaceAsk<Void>.outdated
                return
            }
            let choice = ask.value
            action.run({
                let url = try result.get()
                let file = try await Self.readFile(url: url, field: choice.field, maxBytes: choice.maxBytes)
                try Task.checkCancellation()
                let response: WorkspaceValue = try await env.api.postMultipart(choice.path, fields: choice.fields, file: file)
                choice.uploaded(response)
            }, in: ask.org)
        }
        .onChange(of: env.session.currentOrgID) { chosen = nil }
        .onChange(of: env.session.user?.id) { chosen = nil }
        .workspaceAction(action)
    }

    nonisolated static func readFile(url: URL, field: String, maxBytes: Int?) async throws -> APIClient.UploadFile {
        guard url.isFileURL else { throw WorkspaceIssue("Choose a file from this device or Files.") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .isRegularFileKey])
        guard info.isRegularFile == true, let size = info.fileSize, size > 0 else {
            throw WorkspaceIssue("Choose a non-empty file.")
        }
        if let maxBytes, size > maxBytes {
            throw WorkspaceIssue("Choose a file up to \(ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file)).")
        }
        // The last path component only, without characters that could break the multipart header.
        let filename = Multipart.safeFilename(url.lastPathComponent)
        return APIClient.UploadFile(field: field, filename: filename,
                                    mimeType: info.contentType?.preferredMIMEType ?? "application/octet-stream",
                                    data: try Data(contentsOf: url, options: .mappedIfSafe))
    }
}

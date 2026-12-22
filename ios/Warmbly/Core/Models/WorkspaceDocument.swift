import Foundation

/// Nested form definitions, automation nodes and provider settings keep unknown fields on edit.
typealias WorkspaceDocument = [String: WorkspaceValue]

enum WorkspaceValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Decimal)
    case string(String)
    case array([Self])
    case object(WorkspaceDocument)

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let n = try? c.decode(Decimal.self) { self = .number(n) }
        else if let a = try? c.decode([Self].self) { self = .array(a) }
        else { self = .object(try c.decode(WorkspaceDocument.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    static func strings(_ values: [String]) -> Self { .array(values.map(Self.string)) }
    static func records(_ records: [WorkspaceDocument]) -> Self { .array(records.map(Self.object)) }
    static func integer(_ value: Int) -> Self { .number(Decimal(value)) }

    var text: String {
        switch self {
        case .string(let value): value
        case .number(let value): value.description
        case .bool(let value): value ? "Yes" : "No"
        default: ""
        }
    }

    var record: WorkspaceDocument {
        if case .object(let value) = self { return value }
        return [:]
    }

    var items: [Self] {
        if case .array(let value) = self { return value }
        return []
    }

    var records: [WorkspaceDocument] {
        items.compactMap { if case .object(let value) = $0 { return value }; return nil }
    }

    var strings: [String] { items.map(\.text).filter { !$0.isEmpty } }
}

extension Dictionary where Key == String, Value == WorkspaceValue {
    func text(_ key: String, _ fallback: String = "") -> String {
        let value = self[key]?.text ?? ""
        return value.isEmpty ? fallback : value
    }

    func firstText(_ keys: [String], fallback: String = "") -> String {
        for key in keys where !text(key).isEmpty { return text(key) }
        return fallback
    }

    func flag(_ key: String, _ fallback: Bool = false) -> Bool {
        if case .bool(let value) = self[key] { return value }
        return fallback
    }

    func int(_ key: String, _ fallback: Int = 0) -> Int { Int(text(key)) ?? fallback }
    func object(_ key: String) -> Self { self[key]?.record ?? [:] }
    func rows(_ key: String) -> [Self] { self[key]?.records ?? [] }
    func strings(_ key: String) -> [String] { self[key]?.strings ?? [] }
    func only(_ keys: [String]) -> Self { filter { keys.contains($0.key) } }

    var recordID: String { text("id") }

    var displayTitle: String {
        let person = [text("first_name"), text("last_name")].filter { !$0.isEmpty }.joined(separator: " ")
        if !person.isEmpty { return person }
        return firstText(["name", "title", "display_name", "email", "label", "domain", "subject", "url", "id"])
    }
}

struct WorkspaceIssue: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Only list/search reads are paged. Mutations never run from a view's load task.
struct WorkspaceQuery: Equatable, Sendable {
    let path: String
    var query: [String: String]
    var search: WorkspaceDocument?
    var key: String
    var cursorInBody: Bool

    init(_ path: String, query: [String: String] = [:], search: WorkspaceDocument? = nil, key: String = "data", cursorInBody: Bool = false) {
        self.path = path
        self.query = query
        self.search = search
        self.key = key
        self.cursorInBody = cursorInBody
    }

    func fetch(_ api: APIClient, cursor: String? = nil) async throws -> WorkspacePage {
        var params = query
        if let cursor, !cursorInBody { params["cursor"] = cursor }
        let response: WorkspaceValue
        if var search {
            if let cursor, cursorInBody { search["cursor"] = .string(cursor) }
            response = try await api.post(path, body: search, query: params)
        } else {
            response = try await api.get(path, query: params)
        }
        let root = response.record
        let rows = root[key]?.records ?? response.records
        let pagination = root.object("pagination")
        let next = pagination.text("next_cursor", root.text("next_cursor"))
        // Only an empty cursor ends the list; one that points back at this page would truncate it silently.
        if !next.isEmpty, next == cursor { throw Self.repeatedCursor }
        // The standard envelope saying more exists with no cursor to reach it: what was read is not the whole list.
        let incomplete = next.isEmpty && pagination.flag("has_more")
        return WorkspacePage(root: root, rows: rows, next: next, incomplete: incomplete)
    }

    /// The server handed back a cursor already read, so the list cannot be read to its end.
    static let repeatedCursor = WorkspaceIssue("The list kept returning the same page, so it couldn't be loaded completely. Try again.")

    /// The server said more rows exist but gave no cursor, so the list cannot be read to its end.
    static let incompletePage = WorkspaceIssue("The list said more results exist but gave no way to load them, so it stopped here. Reload it from the top to try again.")
}

struct WorkspacePage: Sendable {
    var root: WorkspaceDocument
    var rows: [WorkspaceDocument]
    var next: String
    /// More rows exist that this page gave no cursor for; the rows are a partial list.
    var incomplete = false
}

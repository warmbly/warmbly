import SwiftUI

/// Native home for Salesforce, Apollo, CompanyEnrich and Clay, scoped to one connection; a workspace switch closes it.
struct IntegrationProviderView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let connection: WorkspaceDocument
    @State private var org: String?

    private var id: String { connection.recordID }

    var body: some View {
        Group {
            if id.isEmpty {
                ContentUnavailableView("Connection not found", systemImage: "questionmark.circle",
                                       description: Text("Open it again from Integrations."))
            } else if !IntegrationAccess.canRead(env.session) {
                ContentUnavailableView("No access", systemImage: "lock",
                                       description: Text("Ask a workspace admin for permission to use integrations."))
            } else {
                switch connection.text("provider") {
                case ConnectorProvider.salesforce: SalesforceConnectorView(connection: connection)
                case ConnectorProvider.apollo: ApolloConnectorView(connection: connection)
                case ConnectorProvider.companyEnrich: CompanyEnrichConnectorView(connection: connection)
                case ConnectorProvider.clay: ClayConnectorView(connection: connection)
                default:
                    ContentUnavailableView("Nothing more to set up", systemImage: "puzzlepiece.extension",
                                           description: Text("This connection is managed from its Integrations page."))
                }
            }
        }
        .presenceResource(id.isEmpty ? nil : "integration_connection:\(id)",
                          action: IntegrationAccess.canWrite(env.session) ? "editing" : "viewing")
        .onAppear { if org == nil { org = env.session.currentOrgID } }
        .onChange(of: env.session.currentOrgID) { _, now in if org != nil, now != org { dismiss() } }
    }
}

/// The provider slugs as `internal/app/integration` registers them.
enum ConnectorProvider {
    static let salesforce = "salesforce"
    static let apollo = "apollo"
    static let companyEnrich = "companyenrich"
    static let clay = "clay"
    static let all: Set<String> = [salesforce, apollo, companyEnrich, clay]
}

enum ConnectorText {
    /// Inbound routes come back as a server path; the API origin serves them, as on the web.
    static func absoluteInboundURL(_ raw: String) -> String {
        if raw.hasPrefix("http") { return raw }
        var origin = AppConfig.serverOrigin.trimmingCharacters(in: .whitespaces)
        while origin.hasSuffix("/") { origin.removeLast() }
        return origin + raw
    }

    static func count(_ value: Int) -> String { value.formatted() }

    static func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String {
        "\(n.formatted()) \(n == 1 ? one : (many ?? one + "s"))"
    }

    static func splitList(_ raw: String) -> [String] {
        raw.components(separatedBy: CharacterSet(charactersIn: ",\n")).map(\.trimmedField).filter { !$0.isEmpty }
    }

    static func date(_ raw: String) -> String {
        raw.isEmpty ? "Never" : IntegrationText.date(raw)
    }
}

/// A compact grid of counters, for import and sync totals.
struct ConnectorStats: View {
    let items: [(String, Int, Color?)]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], alignment: .leading, spacing: 12) {
            ForEach(items, id: \.0) { label, value, tint in
                VStack(alignment: .leading, spacing: 2) {
                    Text(value.formatted()).font(.title3.weight(.semibold).monospacedDigit())
                        .foregroundStyle(tint ?? WTheme.ink)
                    Text(label).font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Shows a provider payload as labelled facts and nested groups, never as raw JSON.
struct ConnectorValueTree: View {
    let value: WorkspaceValue
    var depth = 0

    var body: some View {
        switch value {
        case .object(let record):
            ForEach(record.keys.sorted(), id: \.self) { key in
                row(ConnectorValueTree.label(key), record[key] ?? .null)
            }
        case .array(let items):
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                row("\(index + 1)", item)
            }
        default:
            Text(ConnectorValueTree.scalar(value)).textSelection(.enabled)
        }
    }

    @ViewBuilder private func row(_ label: String, _ item: WorkspaceValue) -> some View {
        switch item {
        case .object(let record) where !record.isEmpty:
            if depth < 4 {
                DisclosureGroup(label) { ConnectorValueTree(value: item, depth: depth + 1) }
            } else {
                LabeledContent(label, value: record.displayTitle.isEmpty ? "\(record.count) fields" : record.displayTitle)
            }
        case .array(let items) where items.contains(where: { if case .object = $0 { return true }; return false }):
            if depth < 4 {
                DisclosureGroup("\(label) (\(items.count))") { ConnectorValueTree(value: item, depth: depth + 1) }
            } else {
                LabeledContent(label, value: "\(items.count) items")
            }
        case .null:
            EmptyView()
        default:
            let text = ConnectorValueTree.scalar(item)
            if !text.isEmpty {
                LabeledContent(label) { Text(text).multilineTextAlignment(.trailing).textSelection(.enabled) }
            }
        }
    }

    static func scalar(_ value: WorkspaceValue) -> String {
        switch value {
        case .array(let items): items.map(scalar).filter { !$0.isEmpty }.joined(separator: ", ")
        case .object(let record): record.displayTitle
        case .null: ""
        default: value.text
        }
    }

    /// `snake_case` and `camelCase` keys read as words.
    static func label(_ key: String) -> String {
        var out = ""
        for ch in key {
            if ch.isUppercase, let last = out.last, last.isLowercase { out.append(" ") }
            out.append(ch)
        }
        return out.workspaceLabel
    }
}

/// A short warning block for anything that spends the customer's provider credits.
struct ConnectorCostNote: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "creditcard")
            .font(.footnote)
            .foregroundStyle(WTheme.warning)
    }
}

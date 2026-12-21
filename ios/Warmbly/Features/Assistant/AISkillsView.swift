import SwiftUI

/// AI skills, connections, always-allowed actions and tools; all need Manage settings except the tool catalog (Use AI).
struct AISkillsView: View {
    @Environment(AppEnvironment.self) private var env

    private var canRead: Bool { !env.session.restricted && env.session.can(.manageSettings) }

    var body: some View {
        if canRead {
            List {
                Section {
                    Text("Teach Remie how your team works, decide what it may do without asking, and connect external tools.")
                        .font(.subheadline)
                        .foregroundStyle(WTheme.inkSecondary)
                }
                Section {
                    NavigationLink { AISkillListView() } label: {
                        WorkspaceRow("Playbooks", "Reusable instructions Remie, research and reply drafts follow",
                                     symbol: "sparkles", color: WTheme.accentDeep)
                    }
                } header: { Text("Skills") }
                Section {
                    NavigationLink { AIToolPoliciesView() } label: {
                        WorkspaceRow("Always allowed", "Actions Remie runs without asking, and making them ask again",
                                     symbol: "checkmark.shield", color: WTheme.positive)
                    }
                    if env.session.can(.useAI) {
                        NavigationLink { AIToolCatalogView() } label: {
                            WorkspaceRow("Remie's tools", "What Remie can read and change with your role",
                                         symbol: "wrench.and.screwdriver", color: WTheme.special)
                        }
                    }
                } header: { Text("Remie") } footer: {
                    Text("Shared conversation history and the AI voice profile are under Workspace settings.")
                }
                Section {
                    NavigationLink { AIConnectionsView() } label: {
                        WorkspaceRow("MCP servers", "External tools you review and enable for Remie",
                                     symbol: "powerplug", color: .indigo)
                    }
                } header: { Text("Connections") }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("AI skills")
            .navigationBarTitleDisplayMode(.inline)
        } else if !env.session.restricted, env.session.can(.useAI) {
            AIToolCatalogView()
        } else {
            ContentUnavailableView("Access changed", systemImage: "lock",
                                   description: Text("AI skills and connections need the Manage settings permission."))
                .navigationTitle("AI skills")
        }
    }
}

// MARK: - Shared

private enum AIFormat {
    static func date(_ raw: String) -> String {
        let parsed = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
        return parsed?.formatted(date: .abbreviated, time: .omitted) ?? ""
    }

    /// One path segment; tool names from MCP servers may carry characters a path cannot.
    static func segment(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")) ?? raw
    }
}

private extension View {
    /// Lists refetch when Remie's settings change elsewhere, and start over in another workspace.
    func aiLive(_ env: AppEnvironment) -> some View {
        self
            .id(env.session.currentOrgID)
            .onChange(of: env.realtime.pulse(for: .ai)) {
                NotificationCenter.default.post(name: .workspaceDidChange, object: nil)
            }
    }

    /// A detail opened in one workspace never edits another.
    func closesOnWorkspaceSwitch(_ env: AppEnvironment, _ dismiss: DismissAction) -> some View {
        onChange(of: env.session.currentOrgID) { dismiss() }
    }
}

// MARK: - Playbooks

private struct AISkillListView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        WorkspaceScreen("Playbooks", .init("ai/skills")) {
            Section {
                Text("Enabled skills are shown to the AI; it reads a skill's full playbook when it needs it. Write down how your team qualifies leads, handles objections or books meetings.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
            }
        } content: { page, _ in
            Section {
                WorkspaceRows(page.rows.sorted { $0.text("name").localizedCaseInsensitiveCompare($1.text("name")) == .orderedAscending },
                              empty: "No skills yet. Add one to teach Remie how your team works.") { row in
                    NavigationLink { AISkillEditor(skill: row) } label: {
                        WorkspaceRow(row.text("name"), row.text("description"), symbol: "sparkles",
                                     color: row.flag("enabled") ? WTheme.accentDeep : WTheme.inkTertiary,
                                     value: row.flag("enabled") ? "" : "Off")
                    }
                }
            }
        }
        .toolbar {
            if env.session.canAct(.manageSettings) {
                ToolbarItem(placement: .primaryAction) {
                    NavigationLink { AISkillEditor(skill: nil) } label: { Label("New skill", systemImage: "plus") }
                }
            }
        }
        .aiLive(env)
    }
}

private struct AISkillEditor: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let skill: WorkspaceDocument?
    private let original: WorkspaceDocument
    @State private var data: WorkspaceDocument

    private static let keys = ["name", "description", "content", "enabled"]
    private static let maxBytes = 32 * 1024

    init(skill: WorkspaceDocument?) {
        self.skill = skill
        let initial = skill?.only(Self.keys) ?? ["name": .string(""), "description": .string(""),
                                                 "content": .string(""), "enabled": .bool(true)]
        original = initial
        _data = State(initialValue: initial)
    }

    private var id: String { skill?.recordID ?? "" }
    private var bytes: Int { data.text("content").utf8.count }
    private var canEdit: Bool { env.session.canAct(.manageSettings) }
    private var valid: Bool { canEdit && !data.text("name").trimmedField.isEmpty && bytes <= Self.maxBytes }

    var body: some View {
        WorkspaceEditor(id.isEmpty ? "New skill" : "Edit skill", valid: valid) {
            if id.isEmpty {
                _ = try await env.api.change(.post, "ai/skills", data)
            } else {
                var body: WorkspaceDocument = [:]
                for key in Self.keys where data[key] != original[key] { body[key] = data[key] ?? .null }
                if !body.isEmpty { _ = try await env.api.change(.patch, "ai/skills/\(id)", body) }
            }
        } content: {
            Section {
                TextField("Objection handling", text: $data.string("name"))
                TextField("How to respond to common pushback", text: $data.string("description"), axis: .vertical)
                    .lineLimit(1...3)
            } header: { Text("Name and description") } footer: {
                Text("Short and memorable; the AI loads a skill by name. The description tells it when to use it.")
            }
            Section {
                Toggle("Enabled", isOn: $data.flag("enabled", default: true))
            } footer: { Text("Only enabled skills are shown to the AI.") }
            Section {
                TextEditor(text: $data.string("content"))
                    .font(WFont.code(13))
                    .frame(minHeight: 260)
                    .textInputAutocapitalization(.sentences)
            } header: { Text("Playbook") } footer: {
                Text(bytes > Self.maxBytes
                     ? "Too long: \(bytes.formatted()) of \(Self.maxBytes.formatted()) bytes."
                     : "Markdown. Plain instructions the AI should follow. \(bytes.formatted()) of \(Self.maxBytes.formatted()) bytes.")
                    .foregroundStyle(bytes > Self.maxBytes ? WTheme.negative : WTheme.inkSecondary)
            }
            if !id.isEmpty, canEdit {
                Section {
                    WorkspaceButton("Delete skill", symbol: "trash", destructive: true,
                                    confirmation: "Delete this skill? The AI will stop using it.") {
                        _ = try await env.api.change(.delete, "ai/skills/\(id)")
                        dismiss()
                    }
                }
            }
        }
        .disabled(!canEdit)
        .closesOnWorkspaceSwitch(env, dismiss)
    }
}

// MARK: - Always allowed

private struct AIToolPoliciesView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        WorkspaceScreen("Always allowed", .init("ai/tool-policies")) {
            Section {
                Text("Actions Remie runs without asking, for everyone in the workspace. Sending, starting things that send, and changing access always ask and never appear here.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
            }
        } content: { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "Nothing runs without asking. Choose Always allow on an approval to add one.") { row in
                    let tool = row.text("tool_name")
                    let who = row.text("created_by_name")
                    let when = AIFormat.date(row.text("created_at"))
                    HStack {
                        WorkspaceRow(RemieTool.action(tool),
                                     [who.isEmpty ? "Allowed" : "Allowed by \(who)", when,
                                      RemieApprovalPolicy.isBillingTool(tool) ? "Store pricing, runs without asking" : ""]
                                         .filter { !$0.isEmpty }.joined(separator: " · "),
                                     symbol: "checkmark.shield", color: WTheme.positive)
                        if env.session.canAct(.manageSettings) {
                            WorkspaceButton("Ask again", confirmation: "Make Remie ask before \"\(RemieTool.action(tool))\" again?") {
                                _ = try await env.api.change(.delete, "ai/tool-policies/\(AIFormat.segment(tool))")
                            }
                        }
                    }
                }
            }
        }
        .aiLive(env)
    }
}

// MARK: - Tool catalog

private struct AIToolCatalogView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var search = ""

    var body: some View {
        WorkspaceScreen("Remie's tools", .init("ai/tools")) {
            Section {
                Text("What Remie can use with your role. Reading runs on its own; changes ask first unless they are always allowed. Tools that send mail always ask and are not listed. Billing is read-only in the app: store orders, renewals and other billing changes can only be skipped here.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
            }
        } content: { page, _ in
            let rows = page.rows
                .filter { search.isEmpty || ($0.text("name") + " " + $0.text("description")).localizedCaseInsensitiveContains(search) }
                .sorted { $0.text("name") < $1.text("name") }
            Section {
                WorkspaceRows(rows, empty: search.isEmpty ? "No tools are available to your role." : "No matches.") { row in
                    NavigationLink { AIToolDetail(tool: row) } label: {
                        WorkspaceRow(RemieTool.action(row.text("name")), row.text("description"),
                                     value: RemieApprovalPolicy.isBillingTool(row.text("name")) ? "Skip only" : "")
                    }
                }
            } header: { Text("\(rows.count) tools") }
        }
        .searchable(text: $search, prompt: "Find a tool")
        .aiLive(env)
    }
}

private struct AIToolDetail: View {
    let tool: WorkspaceDocument

    private var schema: WorkspaceDocument { tool.object("input_schema") }
    private var required: Set<String> { Set(schema.strings("required")) }

    var body: some View {
        List {
            Section {
                Text(tool.text("description", "No description."))
                    .textSelection(.enabled)
                LabeledContent("Name") { Text(tool.text("name")).font(WFont.code(13)).textSelection(.enabled) }
            } footer: {
                if RemieApprovalPolicy.isBillingTool(tool.text("name")) {
                    Text("Billing is read-only in the app. When Remie asks to run this, you can only skip it here.")
                } else if RemieApprovalPolicy.routeTools.contains(tool.text("name")) {
                    Text("In the app, a call to a billing or store purchase route can only be skipped, and so can one whose route can't be read in full.")
                }
            }
            let properties = schema.object("properties")
            Section("Inputs") {
                if properties.isEmpty {
                    Text("Takes no input.").foregroundStyle(.secondary)
                }
                ForEach(properties.keys.sorted(), id: \.self) { key in
                    let property = properties.object(key)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(key).font(WFont.code(13.5)).foregroundStyle(WTheme.ink)
                            Spacer()
                            Text([property.text("type"), required.contains(key) ? "required" : ""]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(WTheme.inkSecondary)
                        }
                        if !property.text("description").isEmpty {
                            Text(property.text("description")).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                        }
                        if !property.strings("enum").isEmpty {
                            Text(property.strings("enum").joined(separator: ", ")).font(.caption).foregroundStyle(WTheme.inkTertiary)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(RemieTool.action(tool.text("name")))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Connections

struct AIConnectionsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var adding = false

    var body: some View {
        WorkspaceScreen("Connections", .init("ai/connections")) {
            Section {
                Text("Connect external MCP servers to give Remie extra tools. Warmbly discovers each server's tools; you review and enable them. Remie always asks before running an external tool, except one you pick as the workspace's web search.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
            }
        } content: { page, _ in
            Section {
                WorkspaceRows(page.rows, empty: "No connections yet. Add an MCP server to extend what Remie can do.") { row in
                    NavigationLink { AIConnectionDetail(server: row) } label: {
                        WorkspaceRow(row.text("name"), AIConnectionDetail.status(row), symbol: "powerplug",
                                     color: !row.text("last_error").isEmpty ? WTheme.negative
                                         : row.flag("enabled") ? WTheme.positive : WTheme.inkTertiary,
                                     value: row.flag("enabled") ? "On" : "Off")
                    }
                }
            } header: { Text("MCP servers") } footer: { Text("Only enabled servers' tools are available to Remie.") }
        }
        .toolbar {
            if env.session.canAct(.manageSettings) {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add server", systemImage: "plus") { adding = true }
                }
            }
        }
        .sheet(isPresented: $adding) {
            NavigationStack { AIConnectionCreate() }
        }
        .aiLive(env)
    }
}

private struct AIConnectionCreate: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var bearer = false
    /// Held only until the request is sent; never shown back.
    @State private var token = ""

    private var trimmedURL: String { url.trimmedField }
    private var valid: Bool {
        env.session.canAct(.manageSettings) && !name.trimmedField.isEmpty
            && trimmedURL.lowercased().hasPrefix("https://") && URL(string: trimmedURL)?.host() != nil
            && (!bearer || !token.trimmedField.isEmpty)
    }

    var body: some View {
        WorkspaceEditor("Add server", submit: "Connect", valid: valid) {
            var body: WorkspaceDocument = [
                "name": .string(name.trimmedField),
                "url": .string(trimmedURL),
                "auth_type": .string(bearer ? "bearer" : "none"),
            ]
            if bearer { body["token"] = .string(token) }
            _ = try await env.api.change(.post, "ai/connections", body)
            token = ""
        } content: {
            Section {
                TextField("Name", text: $name)
                TextField("https://mcp.example.com/mcp", text: $url)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } footer: {
                Text("An https URL to a streamable-HTTP MCP endpoint. Private and local addresses are refused.")
            }
            Section {
                Picker("Authentication", selection: $bearer) {
                    Text("None").tag(false)
                    Text("Bearer token").tag(true)
                }
                .pickerStyle(.segmented)
                if bearer {
                    SecureField("Token", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                }
            } footer: {
                Text(bearer ? "Stored encrypted. Never shown again." : "Warmbly sends no credential to this server.")
            }
            Section {
                Text("Warmbly connects and lists the server's tools, but leaves it off until you review them and turn it on.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
        .onDisappear { token = "" }
        .closesOnWorkspaceSwitch(env, dismiss)
    }
}

private struct AIConnectionDetail: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var server: WorkspaceDocument
    @State private var action = WorkspaceAction()
    @State private var confirmEnable = false
    @State private var pendingSearch: String?
    @State private var renaming = false
    @State private var replacingToken = false
    @State private var confirmDelete = false

    init(server: WorkspaceDocument) { _server = State(initialValue: server) }

    static func status(_ row: WorkspaceDocument) -> String {
        if !row.text("last_error").isEmpty { return "Couldn't reach it" }
        let count = row.rows("discovered_tools").count
        return count == 1 ? "1 tool" : "\(count) tools"
    }

    private var id: String { server.recordID }
    private var tools: [WorkspaceDocument] { server.rows("discovered_tools") }
    private var canEdit: Bool { env.session.canAct(.manageSettings) }
    private var searchChoices: [String] {
        tools.filter { $0.flag("search_capable") || $0.text("name") == server.text("search_tool") }.map { $0.text("name") }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Server URL") {
                    Text(server.text("url")).font(.footnote).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
                LabeledContent("Authentication", value: server.text("auth_type") == "bearer" ? "Bearer token, stored encrypted" : "None")
                Toggle("Available to Remie", isOn: Binding(
                    get: { server.flag("enabled") },
                    set: { on in if on { confirmEnable = true } else { patch(["enabled": .bool(false)]) } }
                ))
                .disabled(!canEdit || (tools.isEmpty && !server.flag("enabled")))
                if !server.text("last_error").isEmpty {
                    Label(server.text("last_error"), systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(WTheme.negative)
                        .textSelection(.enabled)
                }
            } footer: {
                if tools.isEmpty { Text("Turn it on once Warmbly has found its tools. Refresh to try again.") }
            }

            Section {
                if tools.isEmpty {
                    Text("No tools found yet.").foregroundStyle(.secondary)
                }
                ForEach(tools.indices, id: \.self) { index in
                    let tool = tools[index]
                    DisclosureGroup {
                        Text(tool.text("description", "No description."))
                            .font(.footnote)
                            .foregroundStyle(WTheme.inkSecondary)
                            .textSelection(.enabled)
                    } label: {
                        HStack {
                            Text(tool.text("name")).font(WFont.code(13.5)).foregroundStyle(WTheme.ink)
                            if tool.flag("search_capable") {
                                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(WTheme.inkSecondary)
                                    .accessibilityLabel("Can search")
                            }
                        }
                    }
                }
            } header: { Text(Self.status(server)) } footer: {
                Text("Remie asks before running any of these tools.")
            }

            if canEdit ? !searchChoices.isEmpty : !server.text("search_tool").isEmpty {
                Section {
                    if canEdit {
                        Picker("Web search tool", selection: Binding(
                            get: { server.text("search_tool") },
                            set: { choice in
                                guard choice != server.text("search_tool") else { return }
                                if choice.isEmpty { patch(["search_tool": .string("")]) } else { pendingSearch = choice }
                            }
                        )) {
                            Text("None").tag("")
                            ForEach(searchChoices, id: \.self) { Text($0).tag($0) }
                        }
                    } else {
                        LabeledContent("Web search tool", value: server.text("search_tool"))
                    }
                } header: { Text("Web search") } footer: {
                    Text("The lead finder and Remie's search_web use this tool without asking. It only ever receives search text. The server must be on.")
                }
            }

            if canEdit {
                Section {
                    Button("Refresh tools", systemImage: "arrow.clockwise") { refresh() }
                    Button("Rename", systemImage: "pencil") { renaming = true }
                    if server.text("auth_type") == "bearer" {
                        Button("Replace token", systemImage: "key") { replacingToken = true }
                    }
                } footer: {
                    Text("Refreshing connects to the server again and lists its tools, which also tests the connection.")
                }
                Section {
                    Button("Disconnect", systemImage: "trash", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .listStyle(.insetGrouped)
        .buttonStyle(.borderless)
        .navigationTitle(server.text("name"))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Turn on \"\(server.text("name"))\"? Remie can use its \(tools.count) tools, always asking first.",
                            isPresented: $confirmEnable, titleVisibility: .visible) {
            Button("Turn on") { patch(["enabled": .bool(true)]) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Use \"\(pendingSearch ?? "")\" as the workspace's web search? It runs without asking and only receives search text.",
                            isPresented: Binding(get: { pendingSearch != nil }, set: { if !$0 { pendingSearch = nil } }),
                            titleVisibility: .visible) {
            Button("Use for web search") {
                if let choice = pendingSearch { patch(["search_tool": .string(choice)]) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Disconnect \"\(server.text("name"))\"? Its tools will be removed from Remie.",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                action.run({
                    _ = try await env.api.change(.delete, "ai/connections/\(id)")
                    dismiss()
                }, in: env.session.currentOrgID)
            }
        }
        .sheet(isPresented: $renaming) {
            NavigationStack {
                AIConnectionField(title: "Rename", label: "Name", initial: server.text("name"), secret: false) { value in
                    try await save(["name": .string(value)])
                }
            }
        }
        .sheet(isPresented: $replacingToken) {
            NavigationStack {
                AIConnectionField(title: "Replace token", label: "New bearer token", initial: "", secret: true,
                                  footer: "The current token is never shown. The new one is stored encrypted and used from the next request.") { value in
                    try await save(["token": .string(value)])
                }
            }
        }
        .workspaceAction(action)
        .closesOnWorkspaceSwitch(env, dismiss)
    }

    private func patch(_ body: WorkspaceDocument) {
        action.run({ try await save(body) }, in: env.session.currentOrgID)
    }

    private func save(_ body: WorkspaceDocument) async throws {
        let updated = try await env.api.change(.patch, "ai/connections/\(id)", body)
        if !updated.record.isEmpty { server = updated.record }
    }

    private func refresh() {
        action.run({
            let updated = try await env.api.change(.post, "ai/connections/\(id)/refresh")
            if !updated.record.isEmpty { server = updated.record }
            action.notice = server.text("last_error").isEmpty
                ? "Connected. Found \(Self.status(server))."
                : "Couldn't reach the server. The error is shown on this page."
        }, in: env.session.currentOrgID)
    }
}

/// One value edited on its own: a name, or a replacement token that is never prefilled.
private struct AIConnectionField: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let label: String
    let secret: Bool
    var footer: String?
    let save: @MainActor (String) async throws -> Void
    @State private var value: String

    init(title: String, label: String, initial: String, secret: Bool, footer: String? = nil,
         save: @escaping @MainActor (String) async throws -> Void) {
        self.title = title
        self.label = label
        self.secret = secret
        self.footer = footer
        self.save = save
        _value = State(initialValue: initial)
    }

    var body: some View {
        WorkspaceEditor(title, valid: !value.trimmedField.isEmpty) {
            try await save(secret ? value : value.trimmedField)
            value = ""
        } content: {
            Section {
                if secret {
                    SecureField(label, text: $value)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                } else {
                    TextField(label, text: $value)
                }
            } footer: {
                if let footer { Text(footer) }
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
        .onDisappear { if secret { value = "" } }
    }
}

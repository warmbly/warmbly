import Combine
import SwiftUI
import Network
import UIKit
import UniformTypeIdentifiers

// MARK: - Screen

/// A list whose load the screen owns, so its toolbar, sheets and realtime pulses can reload it.
struct DevScreen<Content: View>: View {
    @Environment(AppEnvironment.self) private var env
    let title: String
    let query: WorkspaceQuery
    let load: WorkspaceLoad
    let domains: [RealtimeDomain]
    let content: (WorkspacePage) -> Content
    /// One follow-up read at a time; the latest one (a pulse, a pull, a retry) wins.
    @State private var rereader = WorkspaceRereader()
    /// The pulses the rows on screen were read at; a newer one refreshes every page shown.
    @State private var readPulses: [Int]?

    init(_ title: String, _ query: WorkspaceQuery, load: WorkspaceLoad, domains: [RealtimeDomain] = [],
         @ViewBuilder content: @escaping (WorkspacePage) -> Content) {
        self.title = title
        self.query = query
        self.load = load
        self.domains = domains
        self.content = content
    }

    private struct Key: Equatable {
        let query: WorkspaceQuery
        let revision: Int
        let owner: WorkspaceOwner?
    }

    var body: some View {
        let owner = env.session.workspaceOwner
        // Every developer list belongs to a workspace; with none open, or another one's rows loaded, nothing shows.
        let visible = owner != nil && load.shows(owner)
        let pulses = domains.map { env.realtime.pulse(for: $0) }
        List {
            if owner != nil, let message = load.issueLine {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                    Button(load.restartNeeded ? "Reload from the top" : "Try again") {
                        reread { await load.retry(env.api, query, owner: owner) }
                    }
                    .disabled(load.loading)
                }
            }
            if let page = load.page, visible {
                content(page)
                if !page.next.isEmpty {
                    Button {
                        reread { await load.fetch(env.api, query, more: true, owner: owner) }
                    } label: {
                        if load.loading { ProgressView() } else { Text("Load more") }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .disabled(load.loading)
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if owner == nil {
                ContentUnavailableView("No workspace open", systemImage: "building.2", description: Text("Open a workspace to see this."))
            } else if load.page == nil || !visible, load.issue == nil {
                ProgressView()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Key(query: query, revision: load.revision, owner: owner)) {
            rereader.cancel()
            guard let owner else { return }
            readPulses = pulses
            // Coming back to the screen keeps every page shown; a new query or owner starts from the first.
            await load.refresh(env.api, query, owner: owner)
        }
        // A realtime pulse refetches every page shown instead of dropping back to the first.
        .onChange(of: pulses) {
            guard let owner, readPulses != nil, readPulses != pulses else { return }
            readPulses = pulses
            reread { await load.refresh(env.api, query, owner: owner) }
        }
        .refreshable(action: pull(owner))
        // A write anywhere in the workspace refetches what this list has shown.
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in
            guard let owner = env.session.workspaceOwner else { return }
            reread { await load.refresh(env.api, query, owner: owner) }
        }
        .onDisappear { rereader.cancel() }
    }

    private func reread(_ read: @escaping @MainActor () async -> Void) {
        rereader.run(read)
    }

    /// The pull joins the reread slot, so a pulse after it replaces it rather than racing it.
    private func pull(_ owner: WorkspaceOwner?) -> @Sendable () async -> Void {
        let rereader = rereader, load = load, api = env.api, query = query
        return { @MainActor in
            guard let owner else { return }
            await rereader.pull { await load.refresh(api, query, owner: owner) }
        }
    }
}

/// Shown in place of a page the member's role does not reach.
struct DevNoAccess: View {
    let message: String
    var body: some View {
        ContentUnavailableView("No access", systemImage: "lock", description: Text(message))
    }
}

// MARK: - Values

extension Dictionary where Key == String, Value == WorkspaceValue {
    /// A uint64 bitmask. Decimal keeps every bit a JSON number carries.
    func devMask(_ key: String) -> UInt64 { UInt64(text(key)) ?? 0 }

    func devDate(_ key: String) -> Date? {
        let raw = text(key)
        guard !raw.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    func devWhen(_ key: String, _ fallback: String = "Never") -> String {
        guard let date = devDate(key) else { return fallback }
        return date.formatted(.relative(presentation: .named))
    }

    func devStamp(_ key: String, _ fallback: String = "None") -> String {
        guard let date = devDate(key) else { return fallback }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    func devNumber(_ key: String) -> Double { Double(text(key)) ?? 0 }
}

extension WorkspaceValue {
    static func devMask(_ value: UInt64) -> WorkspaceValue { .number(Decimal(value)) }
}

enum DevAddress {
    /// An IP address or CIDR block, the two forms the server stores.
    static func valid(_ raw: String) -> Bool {
        let parts = raw.trimmedField.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let host = parts.first, !host.isEmpty, parts.count <= 2 else { return false }
        let v4 = IPv4Address(host) != nil
        guard v4 || IPv6Address(host) != nil else { return false }
        guard parts.count == 2 else { return true }
        guard let prefix = Int(parts[1]) else { return false }
        return (0...(v4 ? 32 : 128)).contains(prefix)
    }
}

enum DevURL {
    static func https(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmedField), url.scheme?.lowercased() == "https",
              let host = url.host(), !host.isEmpty else { return false }
        return true
    }

    static func web(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmedField), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host(), !host.isEmpty else { return false }
        return true
    }

    static func host(_ raw: String) -> String { URL(string: raw.trimmedField)?.host() ?? "" }
}

/// A pasted link is read only on the server's published dashboard (`app_url`) at its purpose's exact route.
enum DevPastedLink {
    /// Why `raw` can't be used as a link to `route`, or nil when it can. `noBase` explains what to do instead.
    static func issue(_ raw: String, route: String, base: URL?, noBase: String) -> String? {
        guard let link = URLComponents(string: raw.trimmedField), let host = link.host?.lowercased(), !host.isEmpty,
              let scheme = link.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return "That isn’t a web link to a Warmbly dashboard."
        }
        guard link.user == nil, link.password == nil, link.fragment == nil else {
            return "That link carries extra data, so it can’t be trusted."
        }
        guard let base, let dashboard = URLComponents(url: base, resolvingAgainstBaseURL: false),
              let expectedHost = dashboard.host?.lowercased(), !expectedHost.isEmpty else { return noBase }
        func port(_ parts: URLComponents) -> Int? {
            parts.port ?? (parts.scheme?.lowercased() == "https" ? 443 : parts.scheme?.lowercased() == "http" ? 80 : nil)
        }
        guard scheme == dashboard.scheme?.lowercased(), host == expectedHost, port(link) == port(dashboard) else {
            return "That link is for \(host), but this app is signed in to \(expectedHost). Choose that server first, or open the link from the app on this server."
        }
        var path = link.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        var basePath = dashboard.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        guard path == basePath + route else { return "That’s a link to this server’s dashboard, but not the right kind." }
        return nil
    }
}

enum DevClipboard {
    /// Secrets stay on this device and leave the clipboard after two minutes.
    @MainActor static func copy(_ value: String, secret: Bool) {
        if secret {
            UIPasteboard.general.setItems([[UTType.plainText.identifier: value]],
                                          options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
        } else {
            UIPasteboard.general.string = value
        }
    }
}

// MARK: - Small views

struct DevTag: View {
    let text: String
    var color: Color = WTheme.inkSecondary

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
            .fixedSize()
    }
}

/// Secrets use the adjacent Copy action so expiration and device-only access apply.
struct SensitiveValueText: View {
    @Environment(\.scenePhase) private var phase
    let value: String

    var body: some View {
        Text(phase == .active ? value : String(repeating: "•", count: 16))
            .textSelection(.disabled)
            .privacySensitive()
    }
}

struct DevValueRow: View {
    let label: String
    let value: String
    var secret = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.subheadline.weight(.medium)).foregroundStyle(WTheme.inkSecondary)
            Group {
                if secret {
                    SensitiveValueText(value: value)
                } else {
                    Text(value).textSelection(.enabled)
                }
            }
                .font(WFont.code(14))
                .foregroundStyle(WTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Button(secret ? "Copy secret" : "Copy", systemImage: "doc.on.doc") {
                DevClipboard.copy(value, secret: secret)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }
}

struct DevMaskValue: View {
    let mask: UInt64
    var body: some View {
        LabeledContent("Bitmask") {
            Text("\(mask) · 0x\(String(mask, radix: 16, uppercase: true))")
                .font(WFont.code(13))
                .textSelection(.enabled)
        }
    }
}

// MARK: - One-time secrets

struct DevSecretItem: Identifiable {
    struct Line: Identifiable {
        let id = UUID()
        let label: String
        let value: String
        var secret = true
    }

    let id = UUID()
    let title: String
    let message: String
    let lines: [Line]
    /// A secret the server returns once must be acknowledged before the sheet closes.
    var oneTime = true
}

struct DevSecretSheet: View {
    @Environment(\.dismiss) private var dismiss
    let item: DevSecretItem
    @State private var stored = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(item.message).foregroundStyle(WTheme.inkSecondary)
                }
                Section {
                    ForEach(item.lines) { line in
                        DevValueRow(label: line.label, value: line.value, secret: line.secret)
                    }
                }
                if item.oneTime {
                    Section {
                        Toggle("I stored it somewhere safe", isOn: $stored)
                    } footer: {
                        Text("Warmbly can’t show it again. If it’s lost, rotate it for a new one.")
                    }
                }
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(item.oneTime && !stored)
                }
            }
            .interactiveDismissDisabled(item.oneTime && !stored)
        }
    }
}

/// A logo the server hosts, with a neutral mark while it loads or when there is none.
struct DevLogo: View {
    let url: String
    var symbol = "app.dashed"
    var size: CGFloat = 34

    var body: some View {
        Group {
            if let link = URL(string: url), url.hasPrefix("https://") {
                AsyncImage(url: link) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: symbol).foregroundStyle(WTheme.inkTertiary)
                }
            } else {
                Image(systemName: symbol).foregroundStyle(WTheme.inkTertiary)
            }
        }
        .frame(width: size, height: size)
        .background(WTheme.fill)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.26))
        .accessibilityHidden(true)
    }
}

// MARK: - API permissions

/// The API permission vocabulary, as `GET /api-keys/permissions` serves it.
struct DevPermissionCatalog: Equatable {
    struct Permission: Identifiable, Equatable {
        let name: String
        let bit: UInt64
        let detail: String
        let category: String
        var id: String { name }
        var index: Int { bit.trailingZeroBitCount }
    }

    var permissions: [Permission]
    var readOnly: UInt64
    var fullAccess: UInt64
    var grantable: UInt64
    var appScopes: UInt64

    init(_ root: WorkspaceDocument) {
        permissions = root.rows("permissions").map {
            Permission(name: $0.text("name"), bit: $0.devMask("value"), detail: $0.text("description"), category: $0.text("category"))
        }
        .filter { $0.bit != 0 }
        readOnly = root.object("presets").devMask("read_only")
        fullAccess = root.object("presets").devMask("full_access")
        grantable = root.devMask("grantable")
        appScopes = root.devMask("app_scopes")
    }

    static func load(_ api: APIClient) async throws -> DevPermissionCatalog {
        let root: WorkspaceDocument = try await api.get("api-keys/permissions")
        return DevPermissionCatalog(root)
    }

    var all: UInt64 { permissions.reduce(0) { $0 | $1.bit } }

    /// Scopes that mint credentials, change who gets in, take mailbox credentials or move data in bulk.
    static let powerfulNames: Set<String> = ["API_KEYS", "MANAGE_TEAM", "CONNECT_EMAILS", "WEBHOOKS", "BULK_CONTACTS", "BULK_CAMPAIGNS"]

    /// A sentence naming the powerful scopes `mask` adds over `before`, or nil when it adds none.
    func risk(_ mask: UInt64, over before: UInt64 = 0) -> String? {
        let added = permissions.filter { Self.powerfulNames.contains($0.name) && mask & $0.bit != 0 && before & $0.bit == 0 }
        guard !added.isEmpty else { return nil }
        return "Anyone holding it can " + added.map { $0.detail.lowercased() }.joined(separator: "; ") + "."
    }

    func granted(_ mask: UInt64) -> [Permission] { permissions.filter { mask & $0.bit != 0 } }

    func mask(for preset: DevPreset, within allowed: UInt64, current: UInt64) -> UInt64 {
        switch preset {
        case .readOnly: readOnly & allowed
        case .fullAccess: fullAccess & allowed
        case .custom: current
        }
    }

    var groups: [(String, [Permission])] {
        let order = ["read", "write", "bulk", "special"]
        let extra = Array(Set(permissions.map(\.category)).subtracting(order)).sorted()
        return (order + extra).compactMap { category in
            let items = permissions.filter { $0.category == category }
            return items.isEmpty ? nil : (category, items)
        }
    }
}

enum DevPreset: String, CaseIterable, Identifiable {
    case readOnly, fullAccess, custom
    var id: Self { self }
    var title: String {
        switch self {
        case .readOnly: "Read only"
        case .fullAccess: "Full access"
        case .custom: "Custom"
        }
    }
}

/// Picks a preset or exact bits; a bit outside `allowed` can be cleared but not set.
struct DevAccessFields: View {
    let catalog: DevPermissionCatalog
    let allowed: UInt64
    @Binding var mask: UInt64
    @State private var preset = DevPreset.custom

    var body: some View {
        Picker("Access", selection: $preset) {
            ForEach(DevPreset.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .onAppear { preset = DevPreset.allCases.first { catalog.mask(for: $0, within: allowed, current: mask) == mask && $0 != .custom && mask != 0 } ?? .custom }
        .onChange(of: preset) {
            if preset != .custom { mask = catalog.mask(for: preset, within: allowed, current: mask) }
        }
        .onChange(of: mask) {
            if preset != .custom, catalog.mask(for: preset, within: allowed, current: mask) != mask { preset = .custom }
        }
        NavigationLink {
            DevPermissionPicker(catalog: catalog, allowed: allowed, mask: $mask)
        } label: {
            LabeledContent("Permissions", value: "\(catalog.granted(mask).count) of \(catalog.granted(allowed).count)")
        }
        DevMaskValue(mask: mask)
        if preset != .custom, catalog.mask(for: preset, within: catalog.all, current: mask) & ~allowed != 0 {
            Text("Some permissions in this preset aren’t in your role, so they’re left out.")
                .font(.footnote).foregroundStyle(WTheme.inkSecondary)
        }
    }
}

struct DevPermissionPicker: View {
    let catalog: DevPermissionCatalog
    let allowed: UInt64
    @Binding var mask: UInt64
    @State private var search = ""

    var body: some View {
        List {
            Section {
                DevMaskValue(mask: mask)
                Button("Select everything allowed") { mask = allowed & catalog.all }
                Button("Clear all", role: .destructive) { mask = 0 }.disabled(mask == 0)
            }
            ForEach(catalog.groups, id: \.0) { category, items in
                let shown = items.filter { search.isEmpty || ($0.name + " " + $0.detail).localizedCaseInsensitiveContains(search) }
                if !shown.isEmpty {
                    Section(category.workspaceLabel) {
                        ForEach(shown) { permission in
                            let reachable = allowed & permission.bit != 0
                            Toggle(isOn: Binding(
                                get: { mask & permission.bit != 0 },
                                set: { on in
                                    if on { mask |= permission.bit } else { mask &= ~permission.bit }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(permission.detail).foregroundStyle(WTheme.ink)
                                    Text("\(permission.name) · bit \(permission.index)")
                                        .font(WFont.code(11)).foregroundStyle(WTheme.inkTertiary)
                                    if !reachable {
                                        Text("Not available to you here").font(.caption).foregroundStyle(WTheme.warning)
                                    }
                                }
                            }
                            .disabled(!reachable && mask & permission.bit == 0)
                        }
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Find a permission")
        .navigationTitle("Permissions")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The permissions a bitmask spells out, read only.
struct DevGrantedList: View {
    let title: String
    let mask: UInt64
    let catalog: DevPermissionCatalog?

    var body: some View {
        List {
            Section { DevMaskValue(mask: mask) }
            if let catalog {
                ForEach(catalog.groups, id: \.0) { category, items in
                    let held = items.filter { mask & $0.bit != 0 }
                    if !held.isEmpty {
                        Section(category.workspaceLabel) {
                            ForEach(held) { permission in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(permission.detail)
                                    Text(permission.name).font(WFont.code(11)).foregroundStyle(WTheme.inkTertiary)
                                }
                            }
                        }
                    }
                }
                let unknown = mask & ~catalog.all
                if unknown != 0 {
                    Section { Text("Also holds bits this server doesn’t name: 0x\(String(unknown, radix: 16, uppercase: true))") }
                }
            } else {
                Section { Text("\(mask.nonzeroBitCount) permissions") }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Event types

struct DevEvent: Identifiable, Equatable {
    let type: String
    let category: String
    let detail: String
    let firehose: Bool
    let deprecated: Bool
    var id: String { type }

    static func catalog(_ rows: [WorkspaceDocument]) -> [DevEvent] {
        rows.map {
            DevEvent(type: $0.text("type"), category: $0.text("category", "other"), detail: $0.text("description"),
                     firehose: $0.flag("firehose"), deprecated: $0.flag("deprecated"))
        }
        .filter { !$0.type.isEmpty }
    }
}

/// Grouped event choice. An empty selection means every standard event.
struct DevEventPicker: View {
    let title: String
    let events: [DevEvent]
    @Binding var selected: [String]
    var emptyMeaning = "Every standard event"

    var body: some View {
        if events.isEmpty {
            WorkspaceStringList(title: title, values: $selected)
        } else {
            NavigationLink {
                DevEventList(events: events, selected: $selected)
            } label: {
                LabeledContent(title, value: selected.isEmpty ? emptyMeaning : "\(selected.count) selected")
            }
        }
    }
}

private struct DevEventList: View {
    let events: [DevEvent]
    @Binding var selected: [String]
    @State private var search = ""

    var body: some View {
        let offered = events.filter { !$0.deprecated || selected.contains($0.type) }
        let shown = offered.filter {
            search.isEmpty || ($0.type + " " + $0.detail + " " + $0.category).localizedCaseInsensitiveContains(search)
        }
        let categories = shown.map(\.category).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        List {
            Section {
                Button("Clear selection") { selected = [] }.disabled(selected.isEmpty)
            } footer: {
                Text("With nothing selected, every standard event is sent. High-volume events are sent only when picked.")
            }
            ForEach(categories, id: \.self) { category in
                Section(category.workspaceLabel) {
                    ForEach(shown.filter { $0.category == category }) { event in
                        Toggle(isOn: Binding(
                            get: { selected.contains(event.type) },
                            set: { on in
                                selected.removeAll { $0 == event.type }
                                if on { selected.append(event.type) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(event.type).font(WFont.code(13)).foregroundStyle(WTheme.ink)
                                if !event.detail.isEmpty {
                                    Text(event.detail).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                                }
                                if event.firehose {
                                    Text("High volume, sent only when picked").font(.caption).foregroundStyle(WTheme.warning)
                                }
                                if event.deprecated {
                                    Text("No longer sent").font(.caption).foregroundStyle(WTheme.inkTertiary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Find an event")
        .navigationTitle("Events")
        .navigationBarTitleDisplayMode(.inline)
    }
}

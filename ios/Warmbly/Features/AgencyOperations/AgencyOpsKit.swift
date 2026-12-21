import SwiftUI
import PhotosUI

// Shared agency operations pieces; every call names the agency and is authorized by staff role, not the open workspace.

/// Shown until the agency's head and clients load, or when that read failed with nothing on screen.
struct AgencyOpsStatus: View {
    let store: AgencyStore

    var body: some View {
        if !store.loaded {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else if let issue = store.issue, store.agency.isEmpty {
            ContentUnavailableView("Couldn’t open the agency", systemImage: "exclamationmark.triangle", description: Text(issue))
        }
    }
}

/// A banner for an agency read that failed after an earlier one succeeded.
struct AgencyStaleNotice: View {
    let store: AgencyStore
    let retry: () -> Void

    var body: some View {
        if store.isStale {
            Section {
                Label("Couldn’t refresh the agency. Showing what loaded before.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WTheme.warning)
                Button("Try again", action: retry)
            }
        }
    }
}

/// One client workspace as the filters and pickers name it.
struct AgencyClientOption: Identifiable, Hashable {
    let id: String
    let name: String
}

extension AgencyStore {
    /// Clients by name, from the agency's client list.
    var clientOptions: [AgencyClientOption] {
        clients.map { AgencyClientOption(id: $0.text("organization_id"), name: $0.text("name", "Client")) }
            .filter { !$0.id.isEmpty }
    }

    func clientName(_ orgID: String) -> String {
        clients.first { $0.text("organization_id") == orgID }?.text("name")
            ?? overviewRow(orgID).text("name", "Client workspace")
    }

    /// Clients whose mailboxes the caller manages, the only ones a vendor account can be handed to.
    var mailboxManagedClients: [AgencyClientOption] {
        overview.rows("clients").filter { $0.flag("manage_mailboxes") }
            .map { AgencyClientOption(id: $0.text("organization_id"), name: $0.text("name", "Client")) }
    }

    /// Clients whose inbox the overview says the caller reads; before the overview loads, every member client.
    var inboxClients: [AgencyClientOption] {
        let rows = overview.rows("clients")
        guard !rows.isEmpty else { return clientOptions }
        return rows.filter { $0["inbox"] != nil && $0.text("access") != "none" }
            .map { AgencyClientOption(id: $0.text("organization_id"), name: $0.text("name", "Client")) }
    }
}

/// Narrows a list to some clients; none chosen means every client the caller reaches.
struct AgencyClientFilter: View {
    let title: String
    let options: [AgencyClientOption]
    @Binding var selected: [String]

    private var summary: String {
        let chosen = options.filter { selected.contains($0.id) }
        if chosen.isEmpty { return "All clients" }
        if chosen.count <= 2 { return chosen.map(\.name).joined(separator: ", ") }
        return "\(chosen.count) clients"
    }

    var body: some View {
        NavigationLink {
            List {
                Section {
                    Button {
                        selected = []
                    } label: {
                        HStack {
                            Text("All clients").foregroundStyle(WTheme.ink)
                            Spacer()
                            if selected.isEmpty { Image(systemName: "checkmark").foregroundStyle(WTheme.accentDeep) }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                }
                Section {
                    if options.isEmpty {
                        Text("No clients to choose from.").foregroundStyle(.secondary)
                    }
                    ForEach(options) { option in
                        Toggle(option.name, isOn: Binding(
                            get: { selected.contains(option.id) },
                            set: { on in
                                selected.removeAll { $0 == option.id }
                                if on { selected.append(option.id) }
                            }
                        ))
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
        } label: {
            LabeledContent(title, value: summary)
        }
    }
}

/// A search term settled a moment after typing stops, so each keystroke is not a request.
struct AgencySettledSearch: ViewModifier {
    @Binding var text: String
    @Binding var settled: String
    let prompt: String

    func body(content: Content) -> some View {
        content
            .searchable(text: $text, prompt: prompt)
            .task(id: text) {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                settled = text.trimmedField
            }
    }
}

extension View {
    func agencySearch(_ text: Binding<String>, settled: Binding<String>, prompt: String) -> some View {
        modifier(AgencySettledSearch(text: text, settled: settled, prompt: prompt))
    }
}

enum AgencyOps {
    /// The display part of an address header entry: `"Ana" <ana@x.com>` reads as Ana.
    static func sender(_ entry: String?) -> String {
        guard let entry, !entry.isEmpty else { return "Unknown sender" }
        let name = entry.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\"", with: "").trimmedField
        return name.isEmpty ? entry.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) : name
    }

    static func date(_ record: WorkspaceDocument, _ key: String) -> Date? { record.devDate(key) }

    static func when(_ record: WorkspaceDocument, _ key: String) -> String {
        guard let date = record.devDate(key) else { return "" }
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// Store amounts are micro-dollars.
    static func micros(_ value: Int64) -> String { AgencyFormat.usd(Double(value) / 1_000_000) }

    static func plural(_ n: Int, _ one: String, _ many: String) -> String {
        "\(n.formatted()) \(n == 1 ? one : many)"
    }
}

/// Picks a photo, re-encodes it to the route's format and size, and uploads it as the multipart field `file`.
struct AgencyImageButton: View {
    let title: String
    var png = false
    var side: CGFloat = 1024
    let upload: @MainActor (APIClient.UploadFile) async throws -> Void
    @State private var item: PhotosPickerItem?
    @State private var action = WorkspaceAction()

    var body: some View {
        PhotosPicker(selection: $item, matching: .images) {
            Label(title, systemImage: "photo.on.rectangle")
        }
        .frame(minHeight: 44)
        .onChange(of: item) { _, picked in
            guard let picked else { return }
            item = nil
            let png = png, side = side
            action.run({
                guard let raw = try await picked.loadTransferable(type: Data.self),
                      let data = AdminImage.encode(raw, png: png, side: side)
                else { throw WorkspaceIssue("That image couldn’t be read. Try another one.") }
                try await upload(.init(field: "file", filename: png ? "image.png" : "image.jpg",
                                       mimeType: png ? "image/png" : "image/jpeg", data: data))
            })
        }
        .workspaceAction(action)
    }
}

/// Runs one agency write: confirms first when asked, sends the caller to a fresh sign-in when the route needs one.
struct AgencyActionButton: View {
    let title: String
    var symbol: String?
    var destructive = false
    var confirmation: String?
    var message: String?
    let perform: @MainActor () async throws -> Void
    @State private var action = WorkspaceAction()
    @State private var ask = false

    var body: some View {
        Button(role: destructive ? .destructive : nil) {
            if confirmation != nil || destructive { ask = true } else { action.run(perform) }
        } label: {
            if let symbol { Label(title, systemImage: symbol) } else { Text(title) }
        }
        .buttonStyle(.borderless)
        .frame(minHeight: 44)
        .confirmationDialog(confirmation ?? "\(title)?", isPresented: $ask, titleVisibility: .visible) {
            Button(title, role: destructive ? .destructive : nil) { action.run(perform) }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let message { Text(message) }
        }
        .workspaceAction(action)
    }
}

import SwiftUI

/// Reads a shared community app link, or a bare listing name, into the one slug it names on this server.
enum IntegrationListingLinkInput {
    enum Failure: LocalizedError, Equatable {
        case empty
        case unreadable
        case credentials
        case extras
        case otherServer(String)
        case noDashboard
        case notAppLink
        case badName

        var errorDescription: String? {
            switch self {
            case .empty: "Paste an app link or type its link name."
            case .unreadable: "That isn't a link the app can read."
            case .credentials: "That link carries a user name or password, so it isn't opened."
            case .extras: "That link has extra parts after the app's address. Use the link exactly as it was shared."
            case let .otherServer(host): "That link is for \(host), not the server this app is signed in to. Choose that server first; the app never switches servers from a link."
            case .noDashboard: "This server doesn't publish its dashboard address, so its links can't be checked. Type the app's link name instead."
            case .notAppLink: "That's not a community app link. App links end in /app/integrations/apps/ followed by the app's link name."
            case .badName: "A link name is 3 to 48 lowercase letters, numbers or single dashes, starting and ending with a letter or number."
            }
        }
    }

    /// Whether the text is a full link rather than a bare link name.
    nonisolated static func isLink(_ raw: String) -> Bool { raw.contains("://") }

    /// A bare listing name, lowercased, checked as the native route checks it.
    nonisolated static func bareSlug(_ raw: String) -> Result<String, Failure> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return .failure(.empty) }
        guard let slug = AppLinkParser.listingSlug(text) else { return .failure(.badName) }
        return .success(slug)
    }

    /// The slug of `<base>/app/integrations/apps/<slug>` on exactly the published scheme, host, port and path prefix.
    @MainActor static func slug(fromLink raw: String, base: URL?) -> Result<String, Failure> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        guard text.count <= 2048, !text.contains("\\"),
              let link = URLComponents(string: text),
              let scheme = link.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = link.host?.lowercased(), !host.isEmpty
        else { return .failure(.unreadable) }
        guard link.percentEncodedUser == nil, link.percentEncodedPassword == nil else { return .failure(.credentials) }
        guard let base else { return .failure(.noDashboard) }
        guard let root = URLComponents(url: base, resolvingAgainstBaseURL: false),
              root.user == nil, root.password == nil,
              scheme == root.scheme?.lowercased(), host == root.host?.lowercased(),
              port(link) == port(root)
        else { return .failure(.otherServer(host)) }
        guard (link.percentEncodedQuery ?? "").isEmpty, (link.percentEncodedFragment ?? "").isEmpty else {
            return .failure(.extras)
        }
        var prefix = root.percentEncodedPath
        while prefix.hasSuffix("/") { prefix.removeLast() }
        prefix += "/app/integrations/apps/"
        let path = link.percentEncodedPath
        guard path.hasPrefix(prefix) else { return .failure(.notAppLink) }
        var segment = String(path.dropFirst(prefix.count))
        if segment.hasSuffix("/") { segment.removeLast() }
        guard !segment.isEmpty else { return .failure(.notAppLink) }
        // Escapes and further segments are refused rather than decoded.
        guard !segment.contains("/"), !segment.contains("%") else { return .failure(.extras) }
        guard let slug = AppLinkParser.listingSlug(segment.lowercased()) else { return .failure(.badName) }
        // The canonical link must also route to this listing in the app's own link parser.
        guard let canonical = canonicalURL(root, slug: slug),
              case let .success(.communityApp(routed)) = AppLinkParser.parse(canonical, dashboard: base), routed == slug
        else { return .failure(.notAppLink) }
        return .success(slug)
    }

    nonisolated private static func canonicalURL(_ root: URLComponents, slug: String) -> URL? {
        var parts = root
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path + "/app/integrations/apps/" + slug
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    nonisolated private static func port(_ parts: URLComponents) -> Int? {
        parts.port ?? (parts.scheme?.lowercased() == "https" ? 443 : parts.scheme?.lowercased() == "http" ? 80 : nil)
    }
}

/// The listing a checked link opened, bound to the member, workspace, access and server that checked it.
struct IntegrationListingTarget: Hashable, Identifiable {
    let slug: String
    let scope: String
    var id: String { scope + "|" + slug }
}

/// Opens a shared community app link after checking it against this server; reads the clipboard only on Paste, installs nothing.
struct IntegrationListingOpenSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let onOpen: (IntegrationListingTarget) -> Void
    @State private var text = ""
    @State private var issue: String?
    @State private var checking = false
    @State private var attempt = 0
    @FocusState private var focused: Bool

    private var scope: String { IntegrationScope.current(env.session) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…/app/integrations/apps/name", text: $text, axis: .vertical)
                        .lineLimit(1...4)
                        .font(WFont.code(13))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.go)
                        .focused($focused)
                        .accessibilityLabel("App link or link name")
                        .onSubmit { open() }
                    PasteButton(payloadType: String.self) { values in
                        if let first = values.first { text = String(first.prefix(4096)) }
                    }
                } header: {
                    Text("App link")
                } footer: {
                    Text("Paste the link someone shared with you, for an app on this server. You can also type just the app's link name, the part after /apps/.")
                }

                Section {
                    if checking {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Checking the app…").foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Checking the app")
                    } else if let issue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(WTheme.negative)
                            .accessibilityLabel("Couldn't open: \(issue)")
                    } else if text.trimmedField.isEmpty {
                        Text("Nothing entered yet.").foregroundStyle(.secondary)
                    }
                    Button { open() } label: {
                        Label(IntegrationListingLinkInput.isLink(text) ? "Open link" : "Open link name", systemImage: "arrow.right.circle")
                    }
                    .disabled(text.trimmedField.isEmpty || checking)
                } footer: {
                    Text("Only links to this server's community apps open here. The app's page shows what it asks for; nothing is installed or approved until you review it and choose to.")
                }
            }
            .navigationTitle("Open an app link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .onChange(of: text) { issue = nil; attempt += 1; checking = false }
            .onChange(of: scope) { attempt += 1; checking = false; issue = nil }
            .onAppear { focused = true }
        }
    }

    private func open() {
        guard !checking else { return }
        issue = nil
        let raw = text
        let started = scope
        attempt += 1
        let mine = attempt
        guard IntegrationAccess.canRead(env.session) else {
            issue = "You don't have access to integrations in this workspace."
            return
        }
        // A bare name is checked before anything is sent.
        if !IntegrationListingLinkInput.isLink(raw), case let .failure(failure) = IntegrationListingLinkInput.bareSlug(raw) {
            issue = failure.localizedDescription
            return
        }
        checking = true
        Task {
            let outcome = await check(raw)
            // The text, member, workspace, access, server or sign-in changed while it ran: its answer is for something else.
            guard mine == attempt, started == scope, raw == text, IntegrationAccess.canRead(env.session) else {
                if mine == attempt { checking = false }
                return
            }
            checking = false
            switch outcome {
            case let .success(slug):
                onOpen(IntegrationListingTarget(slug: slug, scope: started))
                dismiss()
            case let .failure(message):
                issue = message.text
            }
        }
    }

    private struct Message: Error { let text: String }

    private func check(_ raw: String) async -> Result<String, Message> {
        let slug: String
        if IntegrationListingLinkInput.isLink(raw) {
            let base: PastedToken.LinkBase
            do {
                base = try await PastedToken.linkBase(env.api)
            } catch {
                return .failure(Message(text: "Couldn't read this server's dashboard address: \(error.localizedDescription)"))
            }
            guard base.current else { return .failure(Message(text: RequestScopeError.serverChanged.localizedDescription)) }
            switch IntegrationListingLinkInput.slug(fromLink: raw, base: base.url) {
            case let .success(found): slug = found
            case let .failure(failure): return .failure(Message(text: failure.localizedDescription))
            }
        } else {
            switch IntegrationListingLinkInput.bareSlug(raw) {
            case let .success(found): slug = found
            case let .failure(failure): return .failure(Message(text: failure.localizedDescription))
            }
        }
        // Confirms the listing is published here before its page opens; unlisted apps are found by name too.
        do {
            let answer: WorkspaceValue = try await env.api.get("integrations/community/\(slug)")
            guard answer.record.text("slug").lowercased() == slug else {
                return .failure(Message(text: "This server answered with a different app. Nothing was opened."))
            }
            return .success(slug)
        } catch let error as APIError {
            if case let .server(status, _) = error {
                if status == 404 { return .failure(Message(text: "There's no published app at that link on this server. It may have been unpublished, or the link is for another server.")) }
                if status == 405 { return .failure(Message(text: "This Warmbly server doesn't offer the community app directory.")) }
            }
            return .failure(Message(text: error.localizedDescription))
        } catch {
            return .failure(Message(text: error.localizedDescription))
        }
    }
}

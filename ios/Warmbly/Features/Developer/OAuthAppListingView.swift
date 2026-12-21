import SwiftUI

/// An app's page in the community directory: publish, edit or take it down.
struct OAuthAppListingView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let app: WorkspaceDocument
    let suspended: Bool
    let blocked: Bool
    @State private var load = WorkspaceLoad()

    private var path: String { "oauth/applications/\(app.recordID)/listing" }

    var body: some View {
        DevScreen("Directory listing", .init(path), load: load, domains: [.apiKeys, .integrations]) { page in
            let listing = page.root.object("listing")
            if listing.isEmpty {
                Section {
                    Text("This app isn’t in the directory. Publishing gives it a page any Warmbly workspace can open by its link, and it’s listed for discovery once enough workspaces use it or an administrator features it.")
                        .foregroundStyle(WTheme.inkSecondary)
                }
                publishControls(nil)
            } else {
                status(listing)
                publishControls(listing)
            }
        }
        .onChange(of: env.session.currentOrgID) { dismiss() }
    }

    @ViewBuilder private func status(_ listing: WorkspaceDocument) -> some View {
        let state = listing.text("status")
        Section {
            LabeledContent("Status") {
                DevTag(text: state.workspaceLabel, color: state == "hidden" ? WTheme.negative : state == "featured" ? WTheme.special : WTheme.positive)
            }
            LabeledContent("Link", value: listing.text("slug"))
            LabeledContent("Tagline", value: listing.text("tagline"))
            LabeledContent("Category", value: listing.text("category").workspaceLabel)
            LabeledContent("Submitted", value: listing.devStamp("submitted_at"))
            if !listing.text("status_note").isEmpty {
                Text(listing.text("status_note")).font(.footnote).foregroundStyle(state == "hidden" ? WTheme.negative : WTheme.inkSecondary)
            }
        } footer: {
            if state == "hidden" {
                Text("An administrator took this listing down. Edits save but it stays hidden until they review it.")
            }
        }
        // Only a live listing has a page to open or share; the link carries no credential.
        if state != "hidden", IntegrationListingLink.validSlug(listing.text("slug")) {
            Section {
                IntegrationListingShare(slug: listing.text("slug"), name: app.text("name"))
                if IntegrationAccess.canRead(env.session) {
                    NavigationLink {
                        IntegrationCommunityAppView(slug: listing.text("slug"))
                    } label: {
                        Label("View listing", systemImage: "square.grid.2x2")
                    }
                }
            } header: {
                Text("Listing page")
            } footer: {
                Text("Members on this server who can see integrations can open the page by its link.")
            }
        }
    }

    @ViewBuilder private func publishControls(_ listing: WorkspaceDocument?) -> some View {
        let unavailable = suspended || blocked || app.text("status") != "active"
        Section {
            NavigationLink {
                OAuthListingEditor(path: path, listing: listing) { load.reload() }
            } label: {
                Label(listing == nil ? "Publish to the directory" : "Edit listing", systemImage: listing == nil ? "paperplane" : "pencil")
            }
            .disabled(unavailable)
            if let listing, listing.text("status") != "hidden" {
                WorkspaceButton("Unpublish", symbol: "eye.slash", destructive: true,
                                confirmation: "Take \(app.text("name")) out of the directory? Workspaces that already authorized it keep their access.") {
                    try await env.api.change(.delete, path)
                    load.reload()
                }
            }
        } footer: {
            if suspended {
                Text("A suspended app can’t be listed.")
            } else if blocked {
                Text("Publishing is blocked for this workspace.")
            } else if app.text("status") != "active" {
                Text("Enable the app before publishing it.")
            }
        }
    }
}

struct OAuthListingEditor: View {
    @Environment(AppEnvironment.self) private var env
    let path: String
    let listing: WorkspaceDocument?
    let saved: () -> Void
    @State private var slug: String
    @State private var tagline: String
    @State private var summary: String
    @State private var category: String
    @State private var install: String
    @State private var support: String
    @State private var privacy: String

    /// The server's directory vocabulary.
    private static let categories = ["crm", "automation", "notifications", "meetings", "data", "verification", "ai", "other"]
    private static let reserved: Set<String> = ["warmbly", "official", "admin", "support"]

    init(path: String, listing: WorkspaceDocument?, saved: @escaping () -> Void) {
        self.path = path
        self.listing = listing
        self.saved = saved
        _slug = State(initialValue: listing?.text("slug") ?? "")
        _tagline = State(initialValue: listing?.text("tagline") ?? "")
        _summary = State(initialValue: listing?.text("description") ?? "")
        _category = State(initialValue: listing?.text("category", "other") ?? "other")
        _install = State(initialValue: listing?.text("install_url") ?? "")
        _support = State(initialValue: listing?.text("support_url") ?? "")
        _privacy = State(initialValue: listing?.text("privacy_url") ?? "")
    }

    private var cleanSlug: String { slug.trimmedField.lowercased() }

    private var problem: String? {
        let s = cleanSlug
        let shape = s.count >= 3 && s.count <= 48 && !s.contains("--") && !s.hasPrefix("-") && !s.hasSuffix("-")
            && s.allSatisfy { ($0.isASCII && ($0.isLowercase || $0.isNumber)) || $0 == "-" }
        if !shape { return "The link needs 3 to 48 lowercase letters, numbers or single dashes, starting and ending with a letter or number." }
        if Self.reserved.contains(s) { return "That link is reserved." }
        let line = tagline.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if line.isEmpty { return "Add a tagline." }
        if line.count > 120 { return "Keep the tagline to 120 characters." }
        if summary.trimmedField.count > 2_000 { return "Keep the description to 2,000 characters." }
        if !DevURL.https(install) { return "The install address must use https." }
        if !support.trimmedField.isEmpty, !DevURL.https(support) { return "The support address must use https." }
        if !privacy.trimmedField.isEmpty, !DevURL.https(privacy) { return "The privacy policy address must use https." }
        return nil
    }

    var body: some View {
        WorkspaceEditor(listing == nil ? "Publish" : "Edit listing", submit: listing == nil ? "Publish" : "Save", valid: problem == nil,
                        confirmation: listing == nil ? "Publish this app? Any Warmbly workspace can open its page and authorize it." : nil,
                        save: save) {
            Section {
                TextField("acme-sync", text: $slug)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: {
                Text("Link")
            } footer: {
                Text("The app’s address in the directory. Another app can’t use the same one.")
            }
            Section("Listing") {
                TextField("Tagline", text: $tagline)
                TextField("Description (optional)", text: $summary, axis: .vertical).lineLimit(3...10)
                Picker("Category", selection: $category) {
                    ForEach(Self.categories, id: \.self) { Text($0 == "crm" ? "CRM" : $0 == "ai" ? "AI" : $0.workspaceLabel).tag($0) }
                }
            }
            Section {
                urlField("Install address", $install)
                urlField("Support address (optional)", $support)
                urlField("Privacy policy (optional)", $privacy)
            } header: {
                Text("Links")
            } footer: {
                Text("The install address is where a workspace starts connecting the app. Every address uses https.")
            }
            if listing != nil {
                Section {
                    Text("Saving a change takes a featured listing out of the featured row. A hidden listing stays hidden.")
                        .font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
            }
            if let problem {
                Section { Text(problem).foregroundStyle(WTheme.warning) }
            }
        }
    }

    private func urlField(_ title: String, _ value: Binding<String>) -> some View {
        TextField(title, text: value)
            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    private func save() async throws {
        try await env.api.change(.put, path, [
            "slug": .string(cleanSlug),
            "tagline": .string(tagline.trimmedField),
            "description": .string(summary.trimmedField),
            "category": .string(category),
            "install_url": .string(install.trimmedField),
            "support_url": .string(support.trimmedField),
            "privacy_url": .string(privacy.trimmedField)
        ])
        saved()
    }
}

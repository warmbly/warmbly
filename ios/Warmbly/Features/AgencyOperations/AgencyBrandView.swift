import SwiftUI
import UIKit

/// The agency's white-label brand, portal look and portal domain; any staff reads, owners and admins change it.
struct AgencyBrandView: View {
    @Environment(AppEnvironment.self) private var env
    let agencyID: String
    /// The agency home's store, when opened from it: its overview names the clients a View as client can open.
    var store: AgencyStore? = nil
    @State private var view: WorkspaceDocument?
    @State private var issue: String?
    @State private var revision = 0
    /// The brand as last saved, and the edit on top of it. Only Save writes the draft.
    @State private var baseline: WorkspaceDocument = [:]
    @State private var draft: WorkspaceDocument = [:]
    @State private var action = WorkspaceAction()
    @State private var discarding = false
    @State private var editingDomain = false
    @State private var viewing: WorkspaceDocument?
    @State private var unsavedBeforeViewing = false
    @Environment(\.dismiss) private var dismiss

    private var canManage: Bool { view?.flag("can_manage") ?? false }
    private var dirty: Bool { draft != baseline }
    private var path: String { "agency/\(agencyID)/brand" }
    /// A server from before the portal theme answers without one and has no icon or sign-in image routes.
    private var hasTheme: Bool { view?["theme"] != nil }

    var body: some View {
        Form {
            if let issue {
                Section {
                    Label(view == nil ? issue : "Couldn’t refresh. Showing what loaded before.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WTheme.negative)
                    Button("Try again") { revision += 1 }
                }
            }
            if let view {
                if !canManage {
                    Section {
                        Text("Only an agency owner or admin can change the branding.").foregroundStyle(WTheme.inkSecondary)
                    }
                }
                identity(view)
                images(view)
                if hasTheme { theme }
                signIn
                domain(view)
                address(view)
                preview
                if let problem, canManage, dirty {
                    Section { Text(problem).foregroundStyle(WTheme.warning) }
                }
            }
        }
        .disabled(action.busy)
        .overlay { if view == nil, issue == nil { ProgressView() } }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Branding")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(dirty)
        .toolbar {
            if dirty {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard") { discarding = true }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(problem != nil || !canManage || action.busy)
                }
            }
        }
        .confirmationDialog("Discard your branding changes?", isPresented: $discarding, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { draft = baseline }
            Button("Discard and leave", role: .destructive) { draft = baseline; dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
        .sheet(isPresented: $editingDomain) {
            NavigationStack {
                AgencyPortalDomainForm(agencyID: agencyID, current: view?.object("portal_domain").text("forms_domain") ?? "") { apply($0) }
            }
        }
        .workspaceAction(action)
        .agencyViewsAsClient($viewing, agencyID: agencyID, access: { store?.access($0) ?? "" }, returnTo: .branding)
        .alert("Save or discard your changes first", isPresented: $unsavedBeforeViewing) {
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text("Viewing a client switches workspace, which would lose the branding changes you haven\u{2019}t saved.")
        }
        .task(id: revision) { await load() }
        .refreshable { await load() }
    }

    // MARK: Sections

    @ViewBuilder private func identity(_ view: WorkspaceDocument) -> some View {
        Section {
            TextField("Brand name", text: $draft.string("display_name"))
            AgencyAccentField(hex: $draft.string("accent_color"))
            TextField("Website, https://…", text: $draft.string("website_url"))
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            Toggle("Hide “Powered by”", isOn: $draft.flag("hide_powered_by"))
                .disabled(!view.flag("full_white_label") && !draft.flag("hide_powered_by"))
        } header: {
            Text("Brand")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Every client workspace shows this on its connect links, shared reports, report emails and forms, unless it sets its own.")
                if !view.flag("full_white_label") {
                    let by = view.object("powered_by").text("name", "Warmbly")
                    Text("Hiding “Powered by \(by)” comes with full white label on the agency’s plan.")
                }
            }
        }
        .disabled(!canManage)
    }

    @ViewBuilder private func images(_ view: WorkspaceDocument) -> some View {
        Section {
            AgencyBrandImageRow(title: "Logo", url: view.object("brand").text("logo_url"), detail: "PNG or JPG, up to 1024 px",
                                canManage: canManage, png: false, side: 1024,
                                upload: { try await upload("logo", $0) }, remove: { try await removeImage("logo") })
            if hasTheme {
                AgencyBrandImageRow(title: "Tab icon", url: view.text("icon_url"), detail: "PNG, up to 512 px",
                                    canManage: canManage, png: true, side: 512,
                                    upload: { try await upload("icon", $0) }, remove: { try await removeImage("icon") })
                AgencyBrandImageRow(title: "Sign-in image", url: view.text("sign_in_image_url"), detail: "PNG or JPG, up to 2560 px",
                                    canManage: canManage, png: false, side: 2560,
                                    upload: { try await upload("sign-in-image", $0) }, remove: { try await removeImage("sign-in-image") })
            }
        } header: {
            Text("Images")
        } footer: {
            Text("Images upload as soon as you pick them; the other fields wait for Save.")
        }
    }

    private var theme: some View {
        let t = $draft.object("theme")
        return Group {
            Section("Portal look") {
                choice("Font", t.string("font"), [("", "Default"), ("system", "System"), ("geometric", "Geometric"), ("serif", "Serif")])
                choice("Corners", t.string("corners"), [("", "Default"), ("sharp", "Sharp"), ("round", "Round")])
                choice("Appearance", t.string("appearance"), [("", "Default"), ("light", "Light"), ("dark", "Dark")])
            }
            Section {
                choice("Layout", t.string("sign_in_layout"), [("", "Default"), ("split", "Split"), ("cover", "Cover")])
                choice("Background", t.string("sign_in_background"), [("", "Default"), ("accent", "Accent colour"), ("dark", "Dark"), ("image", "Sign-in image")])
                TextField("Heading", text: t.string("sign_in_heading"))
                TextField("Message", text: t.string("sign_in_message"), axis: .vertical).lineLimit(2...5)
            } header: {
                Text("Sign-in page")
            } footer: {
                Text("Heading up to 60 characters, message up to 200. Leave anything empty for the default.")
            }
            Section("Help links") {
                TextField("Support email", text: t.string("support_email"))
                    .keyboardType(.emailAddress).textInputAutocapitalization(.never).autocorrectionDisabled()
                ForEach([("support_url", "Support page"), ("terms_url", "Terms"), ("privacy_url", "Privacy policy")], id: \.0) { key, label in
                    TextField("\(label), https://…", text: t.string(key))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            }
        }
        .disabled(!canManage)
    }

    private var signIn: some View {
        Section {
            Picker("Clients sign in", selection: $draft.string("portal_sign_in", default: "portal")) {
                Text("On your portal domain").tag("portal")
                Text("On the main address").tag("warmbly")
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } header: {
            Text("Where clients sign in")
        } footer: {
            Text(draft.text("portal_sign_in", "portal") == "warmbly"
                 ? "Clients sign in on a page on the main address that shows your brand, then return to your portal."
                 : "The sign-in form is served from your domain. Either way, a portal session reaches only your client workspaces.")
        }
        .disabled(!canManage)
    }

    @ViewBuilder private func domain(_ view: WorkspaceDocument) -> some View {
        let status = view.object("portal_domain")
        let host = status.text("forms_domain")
        Section {
            if host.isEmpty {
                Text("No portal domain. Client links use the shared portal address.").foregroundStyle(WTheme.inkSecondary)
            } else {
                LabeledContent("Domain") { Text(host).textSelection(.enabled) }
                LabeledContent("Status") {
                    DevTag(text: status.flag("forms_domain_verified") ? "Verified" : AgencyDomainState.title(status.text("status")),
                           color: status.flag("forms_domain_verified") ? WTheme.positive : WTheme.warning)
                }
                if !status.text("message").isEmpty, !status.flag("forms_domain_verified") {
                    Text(status.text("message")).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
                if !status.text("observed").isEmpty {
                    LabeledContent("DNS shows") { Text(status.text("observed")).font(WFont.code(12)).textSelection(.enabled) }
                }
                if status.flag("forms_host_unresolvable") {
                    Text("This instance’s portal address doesn’t resolve, so nothing can verify yet. The operator has to fix it.")
                        .font(.footnote).foregroundStyle(WTheme.negative)
                }
            }
        } header: {
            Text("Portal domain")
        } footer: {
            Text("One subdomain for every client’s connect links and reports, where clients can open their dashboard too.")
        }
        if !host.isEmpty, !status.flag("forms_domain_verified") {
            Section {
                if !status.text("cname_target").isEmpty {
                    AgencyDNSRow(type: "CNAME", name: host, value: status.text("cname_target"))
                }
                if !status.text("txt_name").isEmpty {
                    AgencyDNSRow(type: "TXT", name: status.text("txt_name"), value: status.text("txt_value"))
                }
            } header: {
                Text("Add these records at your DNS provider")
            }
        }
        let edge = status.rows("edge_records").filter { !$0.flag("ok") }
        if !host.isEmpty, !edge.isEmpty {
            Section("Still needed for HTTPS") {
                ForEach(WorkspaceKeyedRow.key(edge)) { item in
                    AgencyDNSRow(type: item.row.text("type", "TXT"), name: item.row.text("name"), value: item.row.text("value"))
                }
            }
        }
        if canManage {
            Section {
                if !host.isEmpty {
                    AgencyActionButton(title: "Check DNS now", symbol: "arrow.clockwise") {
                        let response = try await env.api.change(.post, "\(path)/domain/verify")
                        apply(response.record)
                    }
                }
                Button { editingDomain = true } label: {
                    Label(host.isEmpty ? "Set a portal domain" : "Change domain", systemImage: "globe")
                }
                if !host.isEmpty {
                    AgencyActionButton(title: "Remove domain", symbol: "trash", destructive: true,
                                       confirmation: "Remove \(host)?",
                                       message: "Client links go back to the shared portal address. Links already sent on \(host) stop working.") {
                        let response = try await env.api.change(.put, "\(path)/domain", ["domain": .string("")])
                        apply(response.record)
                    }
                }
            }
        }
    }

    @ViewBuilder private func address(_ view: WorkspaceDocument) -> some View {
        let base = view.text("portal_base_url")
        if !base.isEmpty {
            Section {
                DevValueRow(label: "Client links are built on", value: base)
            } footer: {
                Text("Connect links and shared reports use this address, and can be embedded on your website from it.")
            }
        }
    }

    /// Clients the caller is a member of, from the agency overview; nothing is read per row.
    private var viewable: [WorkspaceDocument] {
        guard let store, store.overviewLoaded else { return [] }
        return store.overview.rows("clients").filter { $0.text("access") != "none" && !$0.agencyOrgID.isEmpty }
            .sorted { $0.text("name").localizedCaseInsensitiveCompare($1.text("name")) == .orderedAscending }
    }

    @ViewBuilder private var preview: some View {
        if store != nil {
            Section {
                Menu {
                    ForEach(viewable, id: \.agencyOrgID) { client in
                        Button(client.text("name", "Client")) {
                            if dirty { unsavedBeforeViewing = true } else { viewing = client }
                        }
                    }
                } label: {
                    Label("View as client", systemImage: "eye").frame(minHeight: 44)
                }
                .disabled(viewable.isEmpty || action.busy)
            } header: {
                Text("See it as a client")
            } footer: {
                Text(viewable.isEmpty
                     ? "Add a client you are a member of first."
                     : "Opens a client\u{2019}s workspace drawn as one of its roles sees it, with its saved brand. You stay signed in as yourself.")
            }
        }
    }

    private func choice(_ title: String, _ selection: Binding<String>, _ options: [(String, String)]) -> some View {
        Picker(title, selection: selection) {
            ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            if !options.contains(where: { $0.0 == selection.wrappedValue }) {
                Text(selection.wrappedValue.workspaceLabel).tag(selection.wrappedValue)
            }
        }
    }

    // MARK: Validation

    private var problem: String? {
        let name = draft.text("display_name").trimmedField
        if name.count > 80 { return "Keep the brand name short." }
        let accent = draft.text("accent_color").trimmedField
        if !accent.isEmpty, accent.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) == nil {
            return "The accent colour must be a hex colour like #0A8DE6."
        }
        if !draft.text("website_url").trimmedField.isEmpty, !AgencyBrandLinks.https(draft.text("website_url")) {
            return "The website must be a full https:// address."
        }
        let t = draft.object("theme")
        if t.text("sign_in_heading").count > 60 { return "Keep the sign-in heading to 60 characters." }
        if t.text("sign_in_message").count > 200 { return "Keep the sign-in message to 200 characters." }
        let email = t.text("support_email").trimmedField
        if !email.isEmpty, email.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) == nil {
            return "The support email doesn’t look like an email address."
        }
        for (key, label) in [("support_url", "support page"), ("terms_url", "terms link"), ("privacy_url", "privacy link")] {
            let raw = t.text(key).trimmedField
            if !raw.isEmpty, !AgencyBrandLinks.https(raw) { return "The \(label) must be a full https:// address." }
        }
        return nil
    }

    // MARK: Network

    private func load() async {
        do {
            let value: WorkspaceValue = try await env.api.get(path)
            try Task.checkCancellation()
            issue = nil
            apply(value.record, reseed: !dirty || view == nil)
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    /// Takes the server's brand. The draft is reseeded only when it holds no unsaved edit.
    private func apply(_ record: WorkspaceDocument, reseed: Bool = false) {
        guard !record.isEmpty else { return }
        view = record
        guard reseed else { return }
        let brand = record.object("brand")
        var seeded: WorkspaceDocument = [
            "display_name": .string(brand.text("display_name")),
            "accent_color": .string(brand.text("accent_color")),
            "website_url": .string(brand.text("website_url")),
            "hide_powered_by": .bool(brand.flag("hide_powered_by")),
            "portal_sign_in": .string(record.text("portal_sign_in", "portal"))
        ]
        if record["theme"] != nil { seeded["theme"] = .object(record.object("theme")) }
        baseline = seeded
        draft = seeded
    }

    private func save() {
        guard problem == nil else { return }
        var body: WorkspaceDocument = [
            "display_name": .string(draft.text("display_name").trimmedField),
            "accent_color": .string(draft.text("accent_color").trimmedField.lowercased()),
            "website_url": .string(draft.text("website_url").trimmedField),
            "hide_powered_by": .bool(draft.flag("hide_powered_by")),
            "portal_sign_in": .string(draft.text("portal_sign_in", "portal"))
        ]
        if hasTheme {
            // A cleared field is left out, which the server reads as its default.
            body["theme"] = .object(draft.object("theme").compactMapValues { value in
                let text = value.text.trimmedField
                return text.isEmpty ? nil : .string(text)
            })
        }
        let request = body
        action.run {
            let response = try await env.api.change(.put, path, request)
            apply(response.record, reseed: true)
        }
    }

    private func upload(_ image: String, _ file: APIClient.UploadFile) async throws {
        let response: WorkspaceValue = try await env.api.postMultipart("\(path)/\(image)", fields: [:], file: file)
        apply(response.record)
    }

    private func removeImage(_ image: String) async throws {
        let response = try await env.api.change(.delete, "\(path)/\(image)")
        apply(response.record)
    }
}

enum AgencyBrandLinks {
    static func https(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmedField), url.scheme?.lowercased() == "https",
              let host = url.host(), host.contains(".") else { return false }
        return true
    }
}

enum AgencyDomainState {
    static func title(_ code: String) -> String {
        switch code {
        case "verified": "Verified"
        case "not_found": "No record found"
        case "wrong_target": "Points elsewhere"
        case "proof_missing": "Ownership record missing"
        case "lookup_error": "Couldn’t check DNS"
        case "no_target": "No portal address"
        case "", "unset": "Not verified"
        default: code.workspaceLabel
        }
    }
}

/// A DNS record to copy into the provider's dashboard.
private struct AgencyDNSRow: View {
    let type: String
    let name: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DevTag(text: type, color: WTheme.accentDeep)
            DevValueRow(label: "Name", value: name)
            DevValueRow(label: "Value", value: value)
        }
        .padding(.vertical, 2)
    }
}

/// An accent colour as the server stores it, `#rrggbb`, picked natively or typed.
private struct AgencyAccentField: View {
    @Binding var hex: String

    var body: some View {
        HStack {
            ColorPicker("Accent colour", selection: Binding(
                get: { Self.color(hex) ?? WTheme.accent },
                set: { hex = Self.hex($0) ?? hex }
            ), supportsOpacity: false)
            if !hex.isEmpty {
                Button("Use default") { hex = "" }.buttonStyle(.borderless).font(.subheadline)
            }
        }
        TextField("Hex, like #0a8de6", text: $hex)
            .font(WFont.code(14))
            .textInputAutocapitalization(.never).autocorrectionDisabled()
    }

    static func color(_ hex: String) -> Color? {
        let raw = hex.trimmedField.replacingOccurrences(of: "#", with: "")
        guard raw.count == 6, let value = UInt32(raw, radix: 16) else { return nil }
        return Color(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    static func hex(_ color: Color) -> String? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(r), byte(g), byte(b))
    }
}

private struct AgencyBrandImageRow: View {
    let title: String
    let url: String
    let detail: String
    let canManage: Bool
    let png: Bool
    let side: CGFloat
    let upload: @MainActor (APIClient.UploadFile) async throws -> Void
    let remove: @MainActor () async throws -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                DevLogo(url: url, symbol: "photo", size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(WTheme.ink)
                    Text(url.isEmpty ? "None · \(detail)" : detail).font(.caption).foregroundStyle(WTheme.inkSecondary)
                }
            }
            if canManage {
                HStack(spacing: 16) {
                    AgencyImageButton(title: url.isEmpty ? "Upload" : "Replace", png: png, side: side, upload: upload)
                    if !url.isEmpty {
                        AgencyActionButton(title: "Remove", destructive: true, confirmation: "Remove the \(title.lowercased())?",
                                           perform: remove)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// Sets or changes the portal domain. A new domain starts unverified until DNS points at the portal.
private struct AgencyPortalDomainForm: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let agencyID: String
    let current: String
    let saved: (WorkspaceDocument) -> Void
    @State private var domain = ""
    @State private var confirming = false
    @State private var action = WorkspaceAction()

    private var cleaned: String {
        var host = domain.trimmedField.lowercased()
        for prefix in ["https://", "http://"] where host.hasPrefix(prefix) { host.removeFirst(prefix.count) }
        return host.split(separator: "/").first.map(String.init) ?? host
    }

    private var valid: Bool {
        cleaned != current && cleaned.range(of: #"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.){2,}[a-z]{2,63}$"#, options: .regularExpression) != nil
    }

    var body: some View {
        Form {
            Section {
                TextField("portal.youragency.com", text: $domain)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            } footer: {
                Text("Use a subdomain you control, like portal.youragency.com. After saving, add the CNAME and TXT records shown, then check DNS.")
            }
            if !domain.isEmpty, !valid {
                Section { Text(cleaned == current ? "That’s already the portal domain." : "Enter a subdomain, like portal.youragency.com.").foregroundStyle(WTheme.warning) }
            }
        }
        .navigationTitle(current.isEmpty ? "Portal domain" : "Change domain")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(action.busy) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { if current.isEmpty { commit() } else { confirming = true } }.disabled(!valid || action.busy)
            }
        }
        .confirmationDialog("Move client links to \(cleaned)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Change domain") { commit() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Links already sent on \(current) stop working, and the new domain serves nothing until its DNS verifies.")
        }
        .interactiveDismissDisabled(action.busy)
        .workspaceAction(action)
        .onAppear { if domain.isEmpty { domain = current } }
    }

    private func commit() {
        let host = cleaned
        action.run {
            let response = try await env.api.change(.put, "agency/\(agencyID)/brand/domain", ["domain": .string(host)])
            saved(response.record)
            dismiss()
        }
    }
}

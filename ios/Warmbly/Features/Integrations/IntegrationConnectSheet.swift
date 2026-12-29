import SwiftUI

/// Connects a built-in provider via system sign-in, a checked key, or a one-time inbound URL.
struct IntegrationConnectSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let entry: WorkspaceDocument
    let taken: [String]

    @State private var action = WorkspaceAction()
    @State private var credentials: [String: String] = [:]
    @State private var salesforce = "production"
    @State private var salesforceDomain = ""
    @State private var connected: WorkspaceDocument?
    @State private var discarding = false
    @State private var chosenIn: String?
    @State private var canReturn = true

    private var provider: String { entry.text("provider") }
    private var name: String { entry.text("name") }
    private var oauth: Bool { entry.text("auth_method") == "oauth" }
    private var fields: [IntegrationCredential] {
        guard !oauth, !IntegrationProviders.inbound.contains(provider), !IntegrationProviders.automationTools.contains(provider) else { return [] }
        let known = IntegrationProviders.credentials(provider)
        if !known.isEmpty { return known }
        return entry.text("auth_method") == "api_key" ? [.init(key: "api_key", label: "\(name) API key")] : []
    }

    private var dirty: Bool { credentials.values.contains { !$0.trimmedField.isEmpty } }
    private var salesforceHost: String { IntegrationProviders.salesforceHost(salesforceDomain) }

    private var valid: Bool {
        if provider == "salesforce", salesforce == "custom", salesforceHost.isEmpty { return false }
        return fields.allSatisfy { !$0.required || !(credentials[$0.key] ?? "").trimmedField.isEmpty }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let connected { done(connected) } else { setup }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(connected == nil ? "Connect \(name)" : "\(name) is connected")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if connected == nil {
                        Button("Cancel") { if dirty { discarding = true } else { dismiss() } }
                            .confirmationDialog("Discard the \(name) details you entered?", isPresented: $discarding, titleVisibility: .visible) {
                                Button("Discard", role: .destructive) { dismiss() }
                                Button("Keep editing", role: .cancel) {}
                            }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if connected == nil {
                        Button(primaryTitle) { connect() }.disabled(!valid || action.busy || (oauth && !canReturn))
                    } else {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .interactiveDismissDisabled(action.busy || dirty || connected?.text("inbound_webhook_url").isEmpty == false)
            .workspaceAction(action)
            .onChange(of: env.session.currentOrgID) { dismiss() }
            .task { if oauth { canReturn = await WorkspaceOAuth.canReturnToApp() } }
        }
    }

    private var primaryTitle: String {
        if oauth { return "Continue" }
        if IntegrationProviders.inbound.contains(provider) { return "Create URL" }
        return "Connect"
    }

    @ViewBuilder private var setup: some View {
        Section {
            Text(entry.text("tagline"))
            if oauth {
                Text("You'll approve access to \(name) in a secure sign-in sheet, then come straight back here.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if IntegrationProviders.inbound.contains(provider) {
                Text("Warmbly creates a private inbound URL for \(name). It's shown once, so keep it somewhere safe or paste it into \(name) right away.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if IntegrationProviders.automationTools.contains(provider) {
                Text("No key needed. After connecting, add an automation that sends Warmbly events to your \(name) webhook URL.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if oauth && !canReturn {
                Label(WorkspaceOAuth.Failure.unsupportedServer.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(WTheme.warning)
                OAuthReturnRecheck(canReturn: Binding<Bool?>(get: { canReturn }, set: { canReturn = $0 ?? canReturn })) { action.error = nil }
            }
        }

        if provider == "salesforce" {
            Section {
                Picker("Environment", selection: $salesforce) {
                    Text("Production").tag("production")
                    Text("Sandbox").tag("sandbox")
                    Text("Custom domain").tag("custom")
                }
                if salesforce == "custom" {
                    TextField("acme.my.salesforce.com", text: $salesforceDomain)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.body.monospaced())
                    if !salesforceDomain.trimmedField.isEmpty && salesforceHost.isEmpty {
                        Text("Enter a host like acme.my.salesforce.com").font(.footnote).foregroundStyle(WTheme.negative)
                    }
                }
            } header: {
                Text("Salesforce environment")
            } footer: {
                Text("The user you sign in as needs API access. Your Salesforce admin may need to approve the Warmbly connected app first.")
            }
        }

        ForEach(fields, id: \.key) { field in
            Section {
                Group {
                    if field.secret {
                        SecureField(field.placeholder.isEmpty ? field.label : field.placeholder, text: binding(field.key))
                    } else {
                        TextField(field.placeholder.isEmpty ? field.label : field.placeholder, text: binding(field.key))
                    }
                }
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.body.monospaced())
            } header: {
                Text(field.label + (field.required ? "" : " (optional)"))
            } footer: {
                if !field.helper.isEmpty { Text(field.helper) }
            }
        }

        if oauth, !entry.strings("scopes").isEmpty {
            Section {
                DisclosureGroup("\(entry.strings("scopes").count) permissions requested") {
                    ForEach(entry.strings("scopes"), id: \.self) { Text($0).font(.footnote.monospaced()) }
                }
            } footer: {
                Text("Tokens are encrypted with your workspace key. Warmbly never sees your password.")
            }
        }
    }

    @ViewBuilder private func done(_ connection: WorkspaceDocument) -> some View {
        let url = connection.text("inbound_webhook_url")
        Section {
            WorkspaceRow(connection.text("label", name), connection.text("external_account_name"),
                         symbol: "checkmark.circle.fill", color: WTheme.positive)
            Text(IntegrationProviders.nextStep(provider, name: name)).font(.subheadline).foregroundStyle(.secondary)
        }
        if !url.isEmpty {
            IntegrationRevealedValue(title: "Inbound URL", value: url,
                                     footer: "Paste this into \(name). It contains a secret and isn't shown again; you can rotate it from the connection later.")
        }
        Section {
            NavigationLink("Open the connection") { IntegrationConnectionView(connection: connection, entry: entry) }
        }
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { credentials[key] ?? "" }, set: { credentials[key] = $0 })
    }

    private func connect() {
        let org = env.session.currentOrgID
        chosenIn = org
        action.run({
            let connection: WorkspaceDocument
            if oauth {
                var start: WorkspaceDocument = ["provider": .string(provider), "label": .string("")]
                if provider == "salesforce" {
                    if salesforce == "custom" {
                        start["environment"] = .string(salesforceHost.contains(".sandbox.") ? "sandbox" : "production")
                        start["domain"] = .string(salesforceHost)
                    } else {
                        start["environment"] = .string(salesforce)
                    }
                }
                let via: WorkspaceOAuth.Return
                do {
                    via = try await WorkspaceOAuth.prepareReturn()
                } catch WorkspaceOAuth.Failure.unsupportedServer {
                    // Shown in place with its own Check again, so nothing starts until the server can return the sign-in.
                    if chosenIn == env.session.currentOrgID { canReturn = false }
                    throw WorkspaceOAuth.Failure.unsupportedServer
                }
                let answer = try await env.api.change(.post, "integrations/oauth/start", start, query: via.query)
                do {
                    connection = try await IntegrationOAuth.connect(env.api, start: answer, via: via)
                } catch WorkspaceOAuth.Failure.cancelled {
                    throw CancellationError()
                }
            } else {
                var config: WorkspaceDocument = [:]
                for field in fields {
                    let value = (credentials[field.key] ?? "").trimmedField
                    if !value.isEmpty { config[field.key] = .string(value) }
                }
                let label = IntegrationProviders.freeLabel(name, taken: taken)
                connection = try await env.api.change(.post, "integrations/connections",
                                                      ["provider": .string(provider), "label": .string(label), "config": .object(config)]).record
            }
            guard chosenIn == env.session.currentOrgID else { return }
            credentials = [:]
            connected = connection
        }, in: org)
    }
}

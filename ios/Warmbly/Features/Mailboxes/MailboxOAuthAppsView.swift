import SwiftUI
import UIKit

/// The workspace's own Google and Microsoft sign-in clients (`/emails/oauth-apps`) for branded consent; secrets are write-only.
struct MailboxOAuthAppsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var list: MailboxOAuthAppList?
    @State private var issue: String?
    @State private var unavailable = false
    @State private var editing: MailboxOAuthProvider?
    @State private var removing: MailboxOAuthProvider?
    @State private var action = WorkspaceAction()

    private static let providers: [MailboxOAuthProvider] = [.gmail, .outlook]

    var body: some View {
        List {
            if unavailable {
                ContentUnavailableView("Not on this server", systemImage: "key.slash",
                                       description: Text("This server signs every mailbox in with its own Google and Microsoft apps, which its operator configures."))
            } else if let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative)
                    Button("Try again") { Task { await load() } }
                }
            }
            if let list {
                ForEach(Self.providers, id: \.self) { provider in
                    providerSection(provider, app: list.data.first { $0.provider == provider.rawValue },
                                    callback: list.callbacks?[provider.rawValue])
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay { if list == nil, issue == nil, !unavailable { ProgressView() } }
        .navigationTitle("Sign-in apps")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: env.session.currentOrgID) {
            list = nil
            await load()
        }
        .refreshable { await load() }
        .workspaceAction(action)
        .sheet(item: $editing) { provider in
            NavigationStack {
                MailboxOAuthAppEditor(provider: provider,
                                      app: list?.data.first { $0.provider == provider.rawValue },
                                      callback: list?.callbacks?[provider.rawValue]) {
                    Task { await load() }
                }
            }
        }
        .confirmationDialog("Remove the \(removing?.label ?? "") app?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible) {
            if let provider = removing {
                Button("Remove", role: .destructive) { remove(provider) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("New sign-ins go back to the server's own app. It can't be removed while mailboxes still hold a sign-in from it.")
        }
    }

    @ViewBuilder private func providerSection(_ provider: MailboxOAuthProvider, app: MailboxOAuthApp?, callback: String?) -> some View {
        Section {
            if let app {
                LabeledContent("Client ID") {
                    Text(app.clientID).font(.footnote.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                if let name = app.appName, !name.isEmpty { LabeledContent("App name", value: name) }
                LabeledContent("Mailboxes", value: "\(app.mailboxes ?? 0)")
                if app.hasSecret == false {
                    Label("Its secret is missing. Save it again before new sign-ins can use this app.", systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(WTheme.warning)
                }
                Button("Edit") { editing = provider }
                Button("Remove", role: .destructive) { removing = provider }
            } else {
                Text("Uses the server's \(provider.label) app.").foregroundStyle(WTheme.inkSecondary)
                Button("Add the workspace's own app") { editing = provider }
            }
            if let redirect = app?.redirectURL ?? callback, !redirect.isEmpty {
                Button {
                    UIPasteboard.general.string = redirect
                    action.notice = "Redirect address copied."
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Redirect address to register").font(.footnote.weight(.semibold)).foregroundStyle(WTheme.inkSecondary)
                        Text(redirect).font(.footnote.monospaced()).foregroundStyle(WTheme.ink)
                    }
                }
            }
        } header: {
            Text(provider.label)
        }
    }

    private func load() async {
        issue = nil
        do {
            list = try await env.api.get("emails/oauth-apps")
            unavailable = false
        } catch is CancellationError {
            return
        } catch let error as APIError {
            if case .server(503, _) = error { unavailable = true } else { issue = error.localizedDescription }
        } catch {
            issue = error.localizedDescription
        }
    }

    private func remove(_ provider: MailboxOAuthProvider) {
        action.run {
            let _: WorkspaceValue = try await env.api.delete("emails/oauth-apps/\(provider.rawValue)")
            await load()
        }
    }
}

extension MailboxOAuthProvider: Identifiable {
    var id: String { rawValue }
}

private struct MailboxOAuthAppEditor: View {
    let provider: MailboxOAuthProvider
    let app: MailboxOAuthApp?
    let callback: String?
    var onSaved: () -> Void

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var appName = ""
    @State private var redirectURL = ""
    @State private var seeded = false

    private var needsSecret: Bool { app == nil || app?.hasSecret == false }
    private var valid: Bool {
        !clientID.trimmingCharacters(in: .whitespaces).isEmpty && (!needsSecret || !clientSecret.isEmpty)
    }

    var body: some View {
        WorkspaceEditor(app == nil ? "\(provider.label) app" : "Edit \(provider.label) app", valid: valid, save: save) {
            Section {
                TextField("Client ID", text: $clientID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField(needsSecret ? "Client secret" : "New client secret (optional)", text: $clientSecret)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("App name shown to people signing in", text: $appName)
            } footer: {
                Text(needsSecret ? "The secret is stored encrypted and never shown again." : "Leave the secret empty to keep the stored one.")
            }
            Section {
                TextField(callback ?? "https://", text: $redirectURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Redirect address")
            } footer: {
                Text("Empty uses the server's own callback\(callback.map { ", \($0)" } ?? ""). Register the same address on the \(provider.label) app.")
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
        .onAppear {
            guard !seeded else { return }
            seeded = true
            clientID = app?.clientID ?? ""
            appName = app?.appName ?? ""
            redirectURL = app?.customRedirect == true ? (app?.redirectURL ?? "") : ""
        }
    }

    private func save() async throws {
        let body = MailboxOAuthAppBody(clientID: clientID.trimmingCharacters(in: .whitespaces),
                                       clientSecret: clientSecret,
                                       appName: appName.trimmingCharacters(in: .whitespaces),
                                       redirectURL: redirectURL.trimmingCharacters(in: .whitespaces))
        let _: MailboxOAuthApp = try await env.api.put("emails/oauth-apps/\(provider.rawValue)", body: body)
        onSaved()
    }
}

import SwiftUI

/// The member's AI permission, and the privacy, terms and support links of the server they use.
struct PrivacySettingsView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var services: AIServices?
    @State private var errorMessage: String?
    @State private var saving = false

    var body: some View {
        let links = env.session.legalLinks
        List {
            Section {
                Toggle(isOn: Binding(get: { env.aiConsent.allowed }, set: { set($0) })) {
                    Label("Allow AI to use your data", systemImage: "sparkles")
                }
                .disabled(saving)
                if let errorMessage {
                    Text(errorMessage).font(.footnote).foregroundStyle(WTheme.negative)
                }
            } header: {
                Text("AI")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(AIDisclosure.summary(services ?? AIServices()))
                    ForEach(AIDisclosure.points(services ?? AIServices())) { Text("\u{2022} \($0.text)") }
                    Text("This covers what you start in this app. AI your workspace runs by itself, such as the inbox agent, is set in Workspace settings.")
                }
            }
            if links.privacy != nil || links.terms != nil || links.support != nil {
                Section {
                    if let url = links.privacy { Link(destination: url) { linkRow("Privacy Policy", "hand.raised") } }
                    if let url = links.terms { Link(destination: url) { linkRow("Terms of Service", "doc.text") } }
                    if let url = links.support { Link(destination: url) { linkRow("Contact support", "questionmark.circle") } }
                } header: {
                    Text("About")
                } footer: {
                    Text("You can delete your account and its data in Settings > Profile.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .tint(WTheme.accent)
        .navigationTitle("Privacy and AI")
        .surfaceTitleDisplayMode()
        .task(id: APIClient.originKey()) {
            await env.session.refreshServerBilling()
            services = try? await env.aiConsent.services()
        }
    }

    private func linkRow(_ title: String, _ symbol: String) -> some View {
        LabeledContent {
            Image(systemName: "arrow.up.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(WTheme.inkTertiary)
                .accessibilityHidden(true)
        } label: {
            Label(title, systemImage: symbol).foregroundStyle(WTheme.ink)
        }
    }

    private func set(_ on: Bool) {
        errorMessage = nil
        guard on else { return env.aiConsent.withdraw() }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await env.aiConsent.require()
            } catch APIError.server(428, _) {
                // They answered Not now; the switch already says so.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

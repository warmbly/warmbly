import SwiftUI

/// `POST /emails/verify` for one address; nothing stored but a paid verifier may spend a credit, so each check is confirmed.
struct MailboxAddressCheckSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var result: MailboxAddressCheck?
    @State private var confirming = false
    @State private var action = WorkspaceAction()

    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("name@example.com", text: $address)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { if trimmed.contains("@") { confirming = true } }
                    Button("Check address") { confirming = true }
                        .disabled(!trimmed.contains("@") || action.busy)
                } footer: {
                    Text("Uses the workspace's verifier: its connected provider when there is one, otherwise Warmbly's built-in check. A connected provider may count it against its credits.")
                }
                if let result {
                    Section("Result") {
                        LabeledContent("Address", value: result.email ?? trimmed)
                        HStack {
                            Text("Verdict")
                            Spacer()
                            StatusPill(text: result.statusLabel, tone: result.tone)
                        }
                        if let reason = result.reason, !reason.isEmpty {
                            Text(reason).font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary)
                        }
                        LabeledContent("Mail server", value: result.hasMX == true ? "Found" : "None found")
                        if result.isCatchAll == true {
                            LabeledContent("Catch-all", value: "Accepts any address")
                        }
                        if let confidence = result.confidence, confidence > 0 {
                            LabeledContent("Confidence", value: "\(confidence)%")
                        }
                    }
                }
            }
            .navigationTitle("Check an address")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Check \(trimmed)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Check") { run() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("A connected verification provider may use a credit for this.")
            }
            .workspaceAction(action)
        }
    }

    private func run() {
        let email = trimmed
        action.run({
            result = try await env.api.post("emails/verify", body: ["email": email])
        }, in: env.session.currentOrgID, announce: false)
    }
}

struct MailboxAddressCheck: Codable, Sendable {
    var email: String?
    /// valid, invalid, risky, unknown, disposable, ...
    var status: String?
    var subStatus: String?
    var reason: String?
    var isCatchAll: Bool?
    var hasMX: Bool?
    var provider: String?
    var confidence: Int?

    enum CodingKeys: String, CodingKey {
        case email, status, reason, provider, confidence
        case subStatus = "sub_status"
        case isCatchAll = "is_catch_all"
        case hasMX = "has_mx"
    }

    var statusLabel: String { (status ?? "unknown").replacingOccurrences(of: "_", with: " ").capitalized }

    var tone: Tone {
        switch status {
        case "valid": .emerald
        case "invalid", "disposable": .rose
        case "risky", "catch_all", "accept_all": .amber
        default: .slate
        }
    }
}

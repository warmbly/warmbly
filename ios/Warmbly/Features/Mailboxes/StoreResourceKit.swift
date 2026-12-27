import AuthenticationServices
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Formatting and gates shared by the store and Warmbly Cloud screens. Money is micro-USD and only ever read here.
enum StoreText {
    static func money(_ micros: Int, currency: String = "USD") -> String {
        (Decimal(micros) / 1_000_000).formatted(.currency(code: currency.isEmpty ? "USD" : currency.uppercased()))
    }

    static func parse(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw)) ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    static func day(_ raw: String) -> String {
        parse(raw)?.formatted(date: .abbreviated, time: .omitted) ?? raw
    }

    static func moment(_ raw: String) -> String {
        parse(raw)?.formatted(date: .abbreviated, time: .shortened) ?? raw
    }

    static func plural(_ n: Int, _ one: String, _ many: String) -> String {
        "\(n.formatted()) \(n == 1 ? one : many)"
    }

    static func provider(_ raw: String) -> String {
        switch raw {
        case "google", "gmail": "Google"
        case "microsoft", "outlook": "Microsoft"
        case "smtp_imap": "SMTP/IMAP"
        default: raw.workspaceLabel
        }
    }

    /// A tone for a status word the server sends.
    static func tone(_ status: String) -> Color {
        switch status {
        case "active", "ok", "connected", "completed", "done", "verified", "set", "healthy": WTheme.positive
        case "failed", "expired", "invalid", "revoked", "redemption", "partially_failed", "blocked", "quarantined", "missing": WTheme.negative
        case "pending", "registering", "connecting", "processing", "charging", "running", "waiting", "transferring_out", "watch", "throttled": WTheme.warning
        default: WTheme.inkSecondary
        }
    }

    /// A secret copied here stays on this device and leaves the clipboard after a minute.
    @MainActor static func copySecret(_ value: String) {
        UIPasteboard.general.setItems([[UTType.plainText.identifier: value]],
                                      options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(60)])
    }
}

/// A short coloured status label.
struct StoreBadge: View {
    let text: String
    var color: Color

    init(_ text: String, color: Color? = nil) {
        self.text = text
        self.color = color ?? StoreText.tone(text)
    }

    var body: some View {
        Text(text.workspaceLabel)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }
}

/// A row that explains why a section is missing, instead of an empty screen.
struct StoreNotice: View {
    let text: String
    var symbol = "info.circle"
    var color: Color = WTheme.inkSecondary

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.subheadline)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Copies a value, secret or not, with a 44pt target that works inside a List row.
struct StoreCopyButton: View {
    let label: String
    let value: String
    var secret = false
    @State private var copied = false

    var body: some View {
        Button {
            if secret { StoreText.copySecret(value) } else { UIPasteboard.general.string = value }
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(copied ? "Copied" : "Copy \(label)")
    }
}

/// A value with a copy button, used for nameservers, records and sign-in details.
struct StoreCopyRow: View {
    let label: String
    let value: String
    var secret = false
    var monospaced = true

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(WTheme.inkSecondary)
                Text(value)
                    .font(monospaced ? .callout.monospaced() : .callout)
                    .foregroundStyle(WTheme.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            StoreCopyButton(label: label, value: value, secret: secret)
        }
        .privacySensitive(secret)
    }
}

/// Whether this server is a self-host, from its public configuration.
enum StoreServer {
    private struct Config: Decodable {
        var selfHosted: Bool?
        enum CodingKeys: String, CodingKey { case selfHosted = "self_hosted" }
    }

    /// Nil when the server could not be asked; screens then offer both halves' reads and let the server answer.
    static func selfHosted(_ api: APIClient) async -> Bool? {
        guard let config: Config = try? await api.get("auth/config", authorized: false) else { return nil }
        return config.selfHosted
    }
}

/// Runs a provider page in the system sheet; when it ends on an unlinked dashboard the member closes it and the server is asked.
@MainActor
final class StoreWebSheet {
    enum Ending { case returned(URL), closed }

    func run(_ url: URL, returnHost: String?, path: String) async throws -> Ending {
        let callback: ASWebAuthenticationSession.Callback = returnHost.map { .https(host: $0, path: path) }
            ?? .customScheme("warmbly-resources")
        let ending: SystemAuthSheet.Ending
        do {
            ending = try await SystemAuthSheet.shared.present(url, callback: callback)
        } catch SystemAuthSheet.Failure.unavailable {
            throw WorkspaceOAuth.Failure.unavailable
        }
        switch ending {
        case let .returned(answer): return .returned(answer)
        // The server is asked whether it finished, so every other ending reads as closed.
        case .closed, .expired, .empty: return .closed
        }
    }

    static func query(_ url: URL) -> [String: String] {
        var out: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] where out[item.name] == nil {
            out[item.name] = item.value ?? ""
        }
        return out
    }
}

/// The access a store screen needs, read from the member's roles. The server is still the gate.
struct StoreAccess {
    let read: Bool
    let manage: Bool
    let settings: Bool

    @MainActor init(_ session: SessionStore) {
        read = session.can(.manageEmails)
        manage = session.canAct(.manageEmails)
        settings = session.canAct(.manageSettings)
    }
}

extension View {
    /// Closes a pushed page or sheet when the workspace changes under it, so no other workspace's resource stays on screen.
    func storeWorkspaceBound() -> some View { modifier(StoreWorkspaceBound()) }
}

private struct StoreWorkspaceBound: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var opened: String??

    func body(content: Content) -> some View {
        content
            .onAppear { if opened == nil { opened = .some(env.session.currentOrgID) } }
            .onChange(of: env.session.currentOrgID) { _, now in
                if let opened, opened != now { dismiss() }
            }
    }
}

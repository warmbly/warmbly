import SwiftUI

/// An import's new rows against the workspace's mailbox allowance, with the native way to ask for more.
struct MailboxImportAllowanceNotice: View {
    let allowance: MailboxAllowance?
    let newCount: Int

    @Environment(AppEnvironment.self) private var env
    @State private var showingLimits = false

    /// Limit requests are made on the Limits page, which only a settings manager can edit.
    private var canRequest: Bool { env.session.canAct(.manageSettings) }

    var body: some View {
        if let text {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.warning)
                        .padding(.top, 2)
                    Text(text)
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if canRequest {
                    Button(allowance?.pendingRequest == nil ? "Request a higher allowance" : "Limits and requests") { showingLimits = true }
                        .font(.system(size: 13.5, weight: .medium))
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Tone.amber.background, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.top, 12)
            .sheet(isPresented: $showingLimits) {
                NavigationStack {
                    OrganizationLimitsView()
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { showingLimits = false } } }
                }
            }
        }
    }

    private var text: String? {
        guard let a = allowance, a.allowance != nil else { return nil }
        let room = max(a.remaining ?? 0, 0)
        guard newCount > room else { return nil }
        let ask = a.pendingRequest != nil ? " A request for more is already waiting for review."
            : canRequest ? "" : " Ask a workspace owner or admin to request more under Settings, Limits."
        if room == 0 {
            return "The workspace's mailbox allowance is full, so the \(Self.count(newCount, "new mailbox", "new mailboxes")) in this list can't connect." + ask
        }
        return "Room for \(Self.count(room, "more mailbox", "more mailboxes")) and \(newCount.formatted()) new in this list. The first \(room.formatted()) connect and the other \((newCount - room).formatted()) are reported as failed, to retry once the allowance is raised." + ask
    }

    private static func count(_ n: Int, _ one: String, _ many: String) -> String { "\(n.formatted()) \(n == 1 ? one : many)" }
}

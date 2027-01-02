import SwiftUI

/// List selection and POST /campaigns/bulk/start|stop|delete (at most 100, one result row per campaign).
@MainActor
@Observable
final class CampaignSelection {
    nonisolated static let max = 100

    var active = false
    private(set) var ids: Set<String> = []
    var pending: Kind?
    /// The campaigns and owner the open confirmation was asked about, fixed when it was asked.
    private(set) var pendingIDs: [String] = []
    private(set) var pendingOwner: WorkspaceOwner?
    /// Campaigns whose start was refused for list risk, offered again with the acknowledgement.
    var risky: [String] = []
    /// Who and where the risky start was refused, so the acknowledgement goes nowhere else.
    private(set) var riskyOwner: WorkspaceOwner?
    var outcome: WorkspaceDocument?

    enum Kind: String, Identifiable {
        case start, stop, delete
        var id: String { rawValue }
        var verb: String {
            switch self {
            case .start: "Start"
            case .stop: "Pause"
            case .delete: "Delete"
            }
        }
    }

    var count: Int { ids.count }

    func contains(_ id: String) -> Bool { ids.contains(id) }

    func toggle(_ id: String) {
        if ids.contains(id) { ids.remove(id) } else if ids.count < Self.max { ids.insert(id) }
    }

    func begin(with id: String) {
        withAnimation(.snappy) {
            active = true
            ids = [id]
        }
    }

    func end() {
        withAnimation(.snappy) {
            active = false
            ids = []
        }
    }

    /// Keeps only campaigns still listed, so an action never reaches one that left the list.
    func keep(_ listed: Set<String>) {
        ids.formIntersection(listed)
        if ids.isEmpty { end() }
    }

    func drop(_ removed: [String]) {
        ids.subtract(removed)
        if active, ids.isEmpty { end() }
    }

    /// Asks to confirm `kind` for exactly the campaigns selected now.
    func ask(_ kind: Kind, session: SessionStore) {
        guard !ids.isEmpty, session.workspaceOwner != nil else { return }
        pendingIDs = Array(ids.sorted().prefix(Self.max))
        pendingOwner = session.workspaceOwner
        pending = kind
    }

    func clearAsk() {
        pending = nil
        pendingIDs = []
        pendingOwner = nil
    }

    func run(_ kind: Kind, api: APIClient, acknowledgeRisk: Bool = false, only: [String]? = nil) async throws -> WorkspaceDocument {
        let targets = only ?? ids.sorted()
        var body: WorkspaceDocument = ["campaign_ids": .strings(Array(targets.prefix(Self.max)))]
        if acknowledgeRisk { body["acknowledge_list_risk"] = .bool(true) }
        let result = try await api.change(.post, "campaigns/bulk/\(kind.rawValue)", body).record
        risky = kind == .start && !acknowledgeRisk
            ? result.rows("results").filter { !$0.flag("ok") && $0.text("code") == "list_bounce_risk" }.map(\.recordID)
            : []
        riskyOwner = risky.isEmpty ? nil : WorkspaceContext.owner
        return result
    }
}

/// Floating bar for selected campaigns.
struct CampaignBulkBar: View {
    @Environment(AppEnvironment.self) private var env
    let selection: CampaignSelection
    let access: CampaignAccess

    var body: some View {
        HStack(spacing: 10) {
            Button("Done") { selection.end() }
                .font(.subheadline.weight(.medium))
                .buttonStyle(CompactHitButtonStyle(tone: WTheme.accent, icon: false))
            Text("\(selection.count) selected")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
            Spacer(minLength: 6)
            // Each 44pt hit frame holds a 30pt chip, so neighbours touch without overlapping.
            HStack(spacing: 0) {
                if access.bulkStart {
                    Button { selection.ask(.start, session: env.session) } label: { Image(systemName: "play.fill") }
                        .accessibilityLabel("Start selected")
                }
                if access.bulkPause {
                    Button { selection.ask(.stop, session: env.session) } label: { Image(systemName: "pause.fill") }
                        .accessibilityLabel("Pause selected")
                }
                if access.bulkDelete {
                    Button(role: .destructive) { selection.ask(.delete, session: env.session) } label: { Image(systemName: "trash") }
                        .buttonStyle(CompactHitButtonStyle(tone: WTheme.negative))
                        .accessibilityLabel("Delete selected")
                }
            }
            .buttonStyle(CompactHitButtonStyle(tone: WTheme.accent))
        }
        .padding(.leading, 14)
        .padding(.trailing, 3)
        .padding(.vertical, 1)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color(.separator).opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
        .padding(.horizontal, 20)
    }
}

/// Confirmation, run and outcome for a bulk call, attached to the list.
struct CampaignBulkModifier: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    let selection: CampaignSelection
    let names: [String: String]
    let reload: () async -> Void
    @State private var action = WorkspaceAction()

    func body(content: Content) -> some View {
        content
            .confirmationDialog(title, isPresented: Binding(
                get: { selection.pending != nil }, set: { if !$0 { selection.clearAsk() } }
            ), titleVisibility: .visible, presenting: selection.pending) { kind in
                Button(kind.verb, role: kind == .delete ? .destructive : nil) { perform(kind) }
                Button("Cancel", role: .cancel) {}
            } message: { kind in
                switch kind {
                case .start: Text("Each campaign starts on its own schedule. One that is not ready says why in the results.")
                case .stop: Text("Sending stops until each campaign is started again.")
                case .delete: Text("Leads stay in your contacts. This can't be undone.")
                }
            }
            .confirmationDialog("Start anyway?", isPresented: Binding(
                get: { !selection.risky.isEmpty && selection.outcome == nil }, set: { if !$0 { selection.risky = [] } }
            ), titleVisibility: .visible) {
                Button("Start \(selection.risky.count) anyway") {
                    let ids = selection.risky
                    let owner = selection.riskyOwner
                    selection.risky = []
                    guard let owner, owner == env.session.workspaceOwner, allowed(.start) else {
                        action.error = WorkspaceAsk<Void>.outdated
                        return
                    }
                    action.run({
                        do {
                            selection.outcome = try await selection.run(.start, api: env.api, acknowledgeRisk: true, only: ids)
                        } catch {
                            // Some may have started before the answer was lost; show what the server has now.
                            await reload()
                            throw error
                        }
                        await reload()
                    }, in: owner.orgID)
                }
                Button("Cancel", role: .cancel) { selection.risky = [] }
            } message: {
                Text("Some lists look likely to bounce. Starting anyway can hurt the sending mailboxes' reputation.")
            }
            .sheet(isPresented: Binding(get: { selection.outcome != nil }, set: { if !$0 { selection.outcome = nil } })) {
                NavigationStack {
                    List {
                        if let outcome = selection.outcome { CampaignBulkOutcome(result: outcome, names: names) }
                    }
                    .navigationTitle("Results")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { selection.outcome = nil } } }
                }
                .presentationDetents([.medium, .large])
            }
            .workspaceAction(action)
    }

    private var title: String {
        guard let kind = selection.pending else { return "" }
        let n = selection.pendingIDs.count
        return "\(kind.verb) \(n) campaign\(n == 1 ? "" : "s")?"
    }

    /// The role is read again when a confirmation is answered, since it may have changed while it was open.
    private func allowed(_ kind: CampaignSelection.Kind) -> Bool {
        let access = CampaignAccess(session: env.session)
        switch kind {
        case .start: return access.bulkStart
        case .stop: return access.bulkPause
        case .delete: return access.bulkDelete
        }
    }

    /// Runs what was confirmed, for the campaigns and workspace it was asked about.
    private func perform(_ kind: CampaignSelection.Kind) {
        let ids = selection.pendingIDs
        let owner = selection.pendingOwner
        selection.clearAsk()
        guard let owner, owner == env.session.workspaceOwner, allowed(kind), !ids.isEmpty else {
            action.error = WorkspaceAsk<Void>.outdated
            return
        }
        action.run({
            let result: WorkspaceDocument
            do {
                result = try await selection.run(kind, api: env.api, only: ids)
            } catch {
                // The outcome is unknown; the list is read again so it shows what actually happened.
                await reload()
                throw error
            }
            selection.end()
            await reload()
            if result.int("failed") > 0 {
                selection.outcome = result
            } else {
                action.notice = "\(result.int("succeeded")) campaign\(result.int("succeeded") == 1 ? "" : "s") \(kind == .start ? "started" : kind == .stop ? "paused" : "deleted")."
            }
        }, in: owner.orgID)
    }
}

/// A 30pt tinted chip drawn inside a 44pt tap target, so a compact bar stays easy to hit.
private struct CompactHitButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var tone: Color
    var icon = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(icon ? Font.subheadline.weight(.semibold) : Font.subheadline.weight(.medium))
            .foregroundStyle(tone)
            .padding(.horizontal, icon ? 0 : 10)
            .frame(minWidth: 30, minHeight: 30, maxHeight: 30)
            .background(tone.opacity(configuration.isPressed ? 0.26 : 0.14), in: Capsule())
            .opacity(isEnabled ? 1 : 0.4)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}

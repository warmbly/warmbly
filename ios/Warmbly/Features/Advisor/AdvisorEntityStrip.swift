import Combine
import Foundation
import SwiftUI

// Advisor findings for one campaign or mailbox, read beside its detail without delaying first paint, shown as one row.

/// The records a finding can open, by the advisor's `entity_type`.
enum AdvisorEntityKind: String {
    case campaign
    case mailbox = "email_account"

    var noun: String { self == .campaign ? "campaign" : "mailbox" }

    /// The finding's own record, or the parent it sits under (a step's campaign).
    static func target(of finding: WorkspaceDocument) -> (kind: Self, id: String)? {
        for (type, id) in [(finding.text("entity_type"), finding.text("entity_id")), (finding.text("parent_type"), finding.text("parent_id"))] {
            if let kind = Self(rawValue: type), !id.isEmpty { return (kind, id) }
        }
        return nil
    }
}

/// Open findings for one record, bound to the member and workspace they were read for.
@MainActor @Observable
final class AdvisorEntityFindings {
    private(set) var rows: [WorkspaceDocument] = []
    private(set) var owner: WorkspaceOwner?
    private(set) var entity: String?
    @ObservationIgnored private var generation = 0

    /// Rows for this record and member only; anything read for another is never shown.
    func rows(for owner: WorkspaceOwner?, entity: String) -> [WorkspaceDocument] {
        owner != nil && owner == self.owner && entity == self.entity ? rows : []
    }

    func clear() {
        generation += 1
        rows = []
        owner = nil
        entity = nil
    }

    func load(_ api: APIClient, kind: AdvisorEntityKind, id: String, owner: WorkspaceOwner) async {
        generation += 1
        let expected = generation
        let key = "\(kind.rawValue):\(id)"
        if self.owner != owner || entity != key { rows = [] }
        do {
            let value: WorkspaceValue = try await api.get("advisor/recommendations", query: [
                "entity_type": kind.rawValue, "entity_id": id, "status": "open", "limit": "20",
            ])
            guard expected == generation else { return }
            rows = AdvisorRanking.sorted(value.record.rows("data").filter { AdvisorEntityKind.target(of: $0).map { $0.id == id } ?? true })
            self.owner = owner
            entity = key
        } catch is CancellationError {
        } catch {
            guard expected == generation else { return }
            // Optional beside the detail: a refusal or a failed read shows nothing rather than an older answer.
            if !ClientReportRefusal.matches(error), self.owner == owner, entity == key { return }
            rows = []
            self.owner = nil
            entity = nil
        }
    }
}

enum AdvisorRanking {
    static func sorted(_ rows: [WorkspaceDocument]) -> [WorkspaceDocument] {
        rows.sorted {
            let a = AdvisorSeverity.of($0.text("severity")), b = AdvisorSeverity.of($1.text("severity"))
            return a.rank != b.rank ? a.rank < b.rank : $0.int("impact") > $1.int("impact")
        }
    }
}

extension AdvisorSeverity {
    var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
}

extension SessionStore {
    /// The Advisor reviews the whole workspace, so a restricted member never reads it.
    var canReadAdvisor: Bool { can(.viewAnalytics) && !restricted }
}

extension View {
    /// Reads `store` for the record while the member may see the Advisor, again after any change in the workspace.
    func advisorEntityFindings(_ store: AdvisorEntityFindings, kind: AdvisorEntityKind, id: String) -> some View {
        modifier(AdvisorEntityLoader(store: store, kind: kind, id: id))
    }
}

private struct AdvisorEntityLoader: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    let store: AdvisorEntityFindings
    let kind: AdvisorEntityKind
    let id: String
    @State private var revision = 0

    private struct Key: Equatable { let owner: WorkspaceOwner?; let allowed: Bool; let id: String; let revision: Int }

    func body(content: Content) -> some View {
        content
            .task(id: Key(owner: env.session.workspaceOwner, allowed: env.session.canReadAdvisor, id: id, revision: revision)) {
                guard env.session.canReadAdvisor, let owner = env.session.workspaceOwner, !id.isEmpty else {
                    store.clear()
                    return
                }
                await store.load(env.api, kind: kind, id: id, owner: owner)
            }
            .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
    }
}

/// One compact row: the most severe finding and how many more there are. Shows nothing when there are none.
struct AdvisorEntityStrip: View {
    enum Style { case plain, grouped }

    @Environment(AppEnvironment.self) private var env
    let store: AdvisorEntityFindings
    let kind: AdvisorEntityKind
    let id: String
    var style: Style = .grouped

    var body: some View {
        let rows = env.session.canReadAdvisor ? store.rows(for: env.session.workspaceOwner, entity: "\(kind.rawValue):\(id)") : []
        if let lead = rows.first {
            switch style {
            case .grouped:
                Section {
                    link(lead, rows: rows)
                } header: {
                    EyebrowLabel("Advisor")
                }
            case .plain:
                link(lead, rows: rows)
                    .padding(.vertical, 6)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
            }
        }
    }

    private func link(_ lead: WorkspaceDocument, rows: [WorkspaceDocument]) -> some View {
        let severity = AdvisorSeverity.of(lead.text("severity"))
        // A severity the answer didn't name is left unsaid rather than called low.
        let named = AdvisorSeverity(rawValue: lead.text("severity"))?.title ?? ""
        let more = rows.count - 1
        return NavigationLink {
            if rows.count == 1 {
                AdvisorFindingView(finding: lead, opensRecord: false) {}
            } else {
                AdvisorEntityFindingsList(store: store, kind: kind, id: id)
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: severity.symbol).foregroundStyle(severity.color).frame(width: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(lead.text("title", "Recommendation")).font(.subheadline.weight(.medium)).foregroundStyle(WTheme.ink).lineLimit(2)
                    Text(([named, lead.text("category").workspaceLabel] + (more > 0 ? ["\(more) more"] : []))
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Advisor: \(named.isEmpty ? "" : "\(named) severity, ")\(lead.text("title", "Recommendation"))\(more > 0 ? ", and \(more) more" : "")")
    }
}

/// Every open finding about one record, kept current by the same store as the strip.
private struct AdvisorEntityFindingsList: View {
    @Environment(AppEnvironment.self) private var env
    let store: AdvisorEntityFindings
    let kind: AdvisorEntityKind
    let id: String

    var body: some View {
        let rows = env.session.canReadAdvisor ? store.rows(for: env.session.workspaceOwner, entity: "\(kind.rawValue):\(id)") : []
        List {
            Section {
                WorkspaceRows(rows, empty: "Nothing needs attention on this \(kind.noun) right now.") { finding in
                    NavigationLink {
                        AdvisorFindingView(finding: finding, opensRecord: false) {}
                    } label: {
                        AdvisorFindingRow(finding: finding, showsRecord: false)
                    }
                }
            } footer: {
                Text("Open recommendations about this \(kind.noun). The Advisor lists the whole workspace.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Advisor")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Opening a record

/// The finding's campaign or mailbox, when the member may open it.
struct AdvisorRecordLink: View {
    @Environment(AppEnvironment.self) private var env
    let finding: WorkspaceDocument

    var body: some View {
        if let target = AdvisorEntityKind.target(of: finding), env.session.can(.viewCampaigns) {
            NavigationLink {
                switch target.kind {
                case .campaign: AdvisorCampaignDestination(id: target.id)
                case .mailbox: ConnectedMailboxDestination(id: target.id)
                }
            } label: {
                Label(target.kind == .campaign ? "Open campaign" : "Open mailbox",
                      systemImage: target.kind == .campaign ? "paperplane" : "envelope")
            }
        }
    }
}

/// Reads one campaign (`GET /campaigns/:id`) in the workspace it was opened from, then shows its detail.
private struct AdvisorCampaignDestination: View {
    @Environment(AppEnvironment.self) private var env
    let id: String
    @State private var campaign: Campaign?
    @State private var openedFor: WorkspaceOwner?
    @State private var issue: String?

    var body: some View {
        Group {
            if let campaign, openedFor == env.session.workspaceOwner, campaign.id.lowercased() == id.lowercased() {
                // The detail caches its store, so it is rebuilt for another campaign.
                CampaignDetailView(campaign: campaign).id(campaign.id)
            } else if let issue {
                ContentUnavailableView {
                    Label("Couldn't open the campaign", systemImage: "paperplane")
                } description: {
                    Text(issue)
                } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView()
            }
        }
        .task(id: "\(env.session.workspaceOwner?.orgID ?? "")|\(id)") { await load() }
    }

    private func load() async {
        guard let owner = env.session.workspaceOwner else { return }
        issue = nil
        if openedFor != owner || campaign?.id.lowercased() != id.lowercased() { campaign = nil }
        do {
            let fresh: Campaign = try await env.api.get("campaigns/\(id)")
            guard owner == env.session.workspaceOwner else { return }
            campaign = fresh
            openedFor = owner
        } catch is CancellationError {
        } catch {
            guard owner == env.session.workspaceOwner else { return }
            campaign = nil
            if case let APIError.server(status, _) = error, status == 403 || status == 404 {
                issue = "This campaign was deleted, or your access doesn't include it."
            } else {
                issue = error.localizedDescription
            }
        }
    }
}

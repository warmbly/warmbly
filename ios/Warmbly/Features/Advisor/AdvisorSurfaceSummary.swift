import Combine
import Foundation
import SwiftUI

// Advisor findings for one list page, read once beside it and shown as a summary line plus row flags.

/// Who and what a surface read was for; rows read for another never show.
struct AdvisorSurfaceRead: Equatable {
    let owner: WorkspaceOwner
    let shell: String
    let surface: AdvisorSurfaceFilter
}

/// Open findings for one surface, bound to the member, workspace and access they were read for.
@MainActor @Observable
final class AdvisorSurfaceFindings {
    /// The server's ceiling for one read, with no further pages.
    nonisolated static let cap = 200

    private(set) var rows: [WorkspaceDocument] = []
    private(set) var readFor: AdvisorSurfaceRead?
    /// Findings by the record they sit on: their own entity and, for a step, its parent campaign.
    @ObservationIgnored private var byEntity: [String: [WorkspaceDocument]] = [:]
    @ObservationIgnored private var generation = 0

    /// Rows for `read` only; anything read for another member, workspace, access or page is never shown.
    func rows(for read: AdvisorSurfaceRead?) -> [WorkspaceDocument] {
        read != nil && read == readFor ? rows : []
    }

    /// The open findings on one row, most severe first.
    func flags(for id: String, read: AdvisorSurfaceRead?) -> [WorkspaceDocument] {
        guard read != nil, read == readFor else { return [] }
        return byEntity[id.lowercased()] ?? []
    }

    /// The read hit the server's ceiling, so a row without a flag may still have a finding.
    func capped(for read: AdvisorSurfaceRead?) -> Bool {
        read != nil && read == readFor && rows.count >= Self.cap
    }

    func clear() {
        generation += 1
        drop()
    }

    private func drop() {
        rows = []
        byEntity = [:]
        readFor = nil
    }

    func load(_ api: APIClient, read: AdvisorSurfaceRead) async {
        generation += 1
        let expected = generation
        if readFor != read { drop() }
        do {
            let value = try await Self.fetch(api, read: read)
            guard expected == generation, !Task.isCancelled else { return }
            let sorted = AdvisorRanking.sorted(value.record.rows("data").filter { $0.text("status", "open") == "open" })
            rows = sorted
            byEntity = Self.index(sorted)
            readFor = read
        } catch is CancellationError {
        } catch {
            guard expected == generation else { return }
            // Refused or read for someone else: nothing stays up. Otherwise the last answer for this same read stays.
            if case let APIError.server(status, _) = error, status == 403 || status == 404 {
                drop()
            } else if error is RequestScopeError || readFor != read {
                drop()
            }
        }
    }

    nonisolated private static func fetch(_ api: APIClient, read: AdvisorSurfaceRead) async throws -> WorkspaceValue {
        let surface = read.surface.rawValue
        return try await WorkspaceContext.$owner.withValue(read.owner) {
            try await api.get("advisor/recommendations", query: [
                "surface": surface, "status": "open", "limit": String(cap),
            ])
        }
    }

    private static func index(_ rows: [WorkspaceDocument]) -> [String: [WorkspaceDocument]] {
        var out: [String: [WorkspaceDocument]] = [:]
        for finding in rows {
            let own = finding.text("entity_id").lowercased()
            let parent = finding.text("parent_id").lowercased()
            for id in Set([own, parent]) where !id.isEmpty {
                out[id, default: []].append(finding)
            }
        }
        return out
    }
}

/// Whether a finding is about the workspace rather than any one row.
private func advisorWorkspaceWide(_ finding: WorkspaceDocument) -> Bool {
    finding.text("entity_id").isEmpty && finding.text("parent_id").isEmpty
}

extension View {
    /// Reads `surface` findings while the Advisor is visible: once per page, and again when `revision` changes.
    func advisorSurfaceFindings(_ store: AdvisorSurfaceFindings, surface: AdvisorSurfaceFilter, revision: Int = 0) -> some View {
        modifier(AdvisorSurfaceLoader(store: store, surface: surface, outside: revision))
    }
}

private struct AdvisorSurfaceLoader: ViewModifier {
    @Environment(AppEnvironment.self) private var env
    let store: AdvisorSurfaceFindings
    let surface: AdvisorSurfaceFilter
    let outside: Int
    @State private var revision = 0

    private struct Key: Equatable { let read: AdvisorSurfaceRead?; let pulse: Int; let outside: Int; let revision: Int }

    func body(content: Content) -> some View {
        content
            .task(id: Key(read: env.session.advisorSurfaceRead(surface), pulse: env.realtime.pulse(for: .advisor),
                          outside: outside, revision: revision)) {
                guard let read = env.session.advisorSurfaceRead(surface) else {
                    store.clear()
                    return
                }
                // Coalesces a burst of pulses into one read.
                if store.readFor == read { try? await Task.sleep(for: .milliseconds(400)) }
                guard !Task.isCancelled else { return }
                await store.load(env.api, read: read)
            }
            .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in revision += 1 }
    }
}

extension SessionStore {
    /// The read a surface summary may make now, or nil when the member may not read the Advisor.
    func advisorSurfaceRead(_ surface: AdvisorSurfaceFilter) -> AdvisorSurfaceRead? {
        guard canReadAdvisor, let owner = workspaceOwner else { return nil }
        return AdvisorSurfaceRead(owner: owner, shell: shellIdentity, surface: surface)
    }
}

// MARK: - Summary line

/// A one-line count of rows needing attention, plus critical and workspace-wide findings no row flag can show.
struct AdvisorSurfaceBar: View {
    @Environment(AppEnvironment.self) private var env
    let store: AdvisorSurfaceFindings
    let surface: AdvisorSurfaceFilter
    var noun = "item"
    var nounPlural = "items"
    /// Side margin, for pages whose own layout already pads it.
    var inset: CGFloat = 14
    /// Called after a finding was reviewed, so the page can read the list again.
    var changed: () -> Void = {}
    @State private var opened: AdvisorSurfaceSheet?

    private var read: AdvisorSurfaceRead? { env.session.advisorSurfaceRead(surface) }

    var body: some View {
        let rows = store.rows(for: read)
        if !rows.isEmpty {
            let urgent = rows.filter { AdvisorSeverity(rawValue: $0.text("severity")) == .critical || advisorWorkspaceWide($0) }
            VStack(alignment: .leading, spacing: 0) {
                Button { opened = .all } label: { line(rows) }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows the open recommendations for this page")
                ForEach(Array(urgent.prefix(2).enumerated()), id: \.offset) { _, finding in
                    Divider().padding(.leading, 34)
                    Button { opened = .finding(finding) } label: { urgentRow(finding) }
                        .buttonStyle(.plain)
                }
            }
            .background(tone(rows).opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tone(rows).opacity(0.18)))
            .padding(.horizontal, inset)
            .padding(.vertical, inset == 0 ? 0 : 4)
            .transition(.opacity)
            .sheet(item: $opened) { sheet in
                NavigationStack {
                    Group {
                        switch sheet {
                        case .all:
                            AdvisorSurfaceFindingsList(store: store, surface: surface, changed: reviewed)
                        case let .finding(finding):
                            AdvisorFindingView(finding: finding) { reviewed() }
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { opened = nil } }
                    }
                }
            }
            // Another member, workspace or access closes what was opened for the last one.
            .onChange(of: read) { opened = nil }
        }
    }

    private func reviewed() { changed() }

    private func tone(_ rows: [WorkspaceDocument]) -> Color {
        rows.contains { AdvisorSeverity(rawValue: $0.text("severity")) == .critical } ? WTheme.negative : WTheme.inkSecondary
    }

    private func line(_ rows: [WorkspaceDocument]) -> some View {
        let critical = rows.filter { AdvisorSeverity(rawValue: $0.text("severity")) == .critical }.count
        let subjects = Set(rows.compactMap { finding -> String? in
            let id = finding.text("parent_id").isEmpty ? finding.text("entity_id") : finding.text("parent_id")
            return id.isEmpty ? nil : id.lowercased()
        }).count
        let capped = store.capped(for: read)
        let text = Self.summary(rows: rows.count, subjects: subjects, critical: critical, capped: capped, noun: noun, plural: nounPlural)
        return HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 13))
                .foregroundStyle(critical > 0 ? WTheme.negative : WTheme.inkTertiary)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                ForEach(AdvisorSeverity.allCases, id: \.self) { severity in
                    let count = rows.filter { AdvisorSeverity(rawValue: $0.text("severity")) == severity }.count
                    if count > 0 {
                        HStack(spacing: 3) {
                            Circle().fill(severity.color).frame(width: 6, height: 6)
                            Text("\(count)\(capped ? "+" : "")").monospacedDigit()
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(WTheme.inkSecondary)
                    }
                }
            }
            .accessibilityHidden(true)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(WTheme.inkTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Advisor: \(text)")
        .accessibilityAddTraits(.isButton)
    }

    private func urgentRow(_ finding: WorkspaceDocument) -> some View {
        let severity = AdvisorSeverity.of(finding.text("severity"))
        let place = advisorWorkspaceWide(finding) ? "Workspace" : finding.text("entity_label")
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: severity.symbol)
                .font(.system(size: 13))
                .foregroundStyle(severity.color)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(finding.text("title", "Recommendation"))
                    .font(.system(size: 13.5))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(2)
                if !place.isEmpty {
                    Text(place).font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    static func summary(rows: Int, subjects: Int, critical: Int, capped: Bool, noun: String, plural: String) -> String {
        let more = capped ? " or more" : ""
        if subjects == 0 {
            return "\(rows)\(more) suggestion\(rows == 1 && !capped ? "" : "s") for this workspace"
        }
        let subject = subjects == 1 && !capped ? noun : plural
        if critical > 0 { return "\(subjects)\(more) \(subject) need\(subjects == 1 && !capped ? "s" : "") urgent attention" }
        return "\(subjects)\(more) \(subject) could be doing better"
    }
}

private enum AdvisorSurfaceSheet: Identifiable {
    case all
    case finding(WorkspaceDocument)

    var id: String {
        switch self {
        case .all: "all"
        case let .finding(finding): "finding:\(finding.recordID)"
        }
    }
}

/// Every open finding for one page: workspace-wide ones first, then the rest by severity.
private struct AdvisorSurfaceFindingsList: View {
    @Environment(AppEnvironment.self) private var env
    let store: AdvisorSurfaceFindings
    let surface: AdvisorSurfaceFilter
    let changed: () -> Void

    var body: some View {
        let read = env.session.advisorSurfaceRead(surface)
        let rows = store.rows(for: read)
        let wide = rows.filter(advisorWorkspaceWide)
        let attached = rows.filter { !advisorWorkspaceWide($0) }
        List {
            if !wide.isEmpty {
                Section("Workspace") { links(wide) }
            }
            Section {
                WorkspaceRows(attached, empty: wide.isEmpty ? "Nothing needs attention on this page right now." : "Nothing about a single record.") { finding in
                    link(finding)
                }
            } header: {
                if !wide.isEmpty { Text("Records") }
            } footer: {
                Text(store.capped(for: read)
                    ? "Showing the first \(AdvisorSurfaceFindings.cap), most urgent first. Open the Advisor and narrow its filters to see the rest."
                    : "Open recommendations shown on \(surface.title).")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Advisor · \(surface.title)")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func links(_ rows: [WorkspaceDocument]) -> some View {
        ForEach(rows, id: \.recordID) { link($0) }
    }

    private func link(_ finding: WorkspaceDocument) -> some View {
        NavigationLink {
            AdvisorFindingView(finding: finding) { changed() }
        } label: {
            AdvisorFindingRow(finding: finding, showsRecord: !advisorWorkspaceWide(finding))
        }
    }
}

// MARK: - Row flag

/// A small severity mark on a list row that has open findings, read from the page's one surface read.
struct AdvisorRowFlag: View {
    @Environment(AppEnvironment.self) private var env
    let store: AdvisorSurfaceFindings
    let surface: AdvisorSurfaceFilter
    let id: String

    var body: some View {
        let flags = store.flags(for: id, read: env.session.advisorSurfaceRead(surface))
        if let lead = flags.first {
            let severity = AdvisorSeverity.of(lead.text("severity"))
            Image(systemName: severity == .low ? "lightbulb" : severity.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(severity == .low ? WTheme.inkTertiary : severity.color)
                .accessibilityLabel("Advisor: \(flags.count) recommendation\(flags.count == 1 ? "" : "s")\(AdvisorSeverity(rawValue: lead.text("severity")).map { ", highest \($0.title.lowercased())" } ?? "")")
        }
    }
}

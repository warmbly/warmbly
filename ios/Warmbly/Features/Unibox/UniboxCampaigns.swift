import SwiftUI

// MARK: - Model

/// What the inbox needs of a campaign from `GET /v1/campaigns`.
struct UniboxCampaign: Codable, Identifiable, Sendable, Hashable {
    var id: String
    var name: String?
    var status: String?

    var title: String { name?.isEmpty == false ? (name ?? "") : "Untitled campaign" }
    /// A draft has sent nothing, so it has no conversations.
    var isLaunched: Bool { status != "draft" }
}

private struct UniboxCampaignPage: Codable, Sendable {
    var data: [UniboxCampaign]?
    var pagination: UniboxCPagination?
}

// MARK: - Directory

/// The campaigns this member can open, for the drawer, the filter and the names on rows.
@MainActor
@Observable
final class UniboxCampaignDirectory {
    /// Launched campaigns, active first, otherwise in the server's order.
    private(set) var launched: [UniboxCampaign] = []
    private(set) var names: [String: String] = [:]
    /// Members without View campaigns never ask for the list.
    private(set) var readable = false

    private var boundScope: UniboxActionScope?
    private var generation = 0
    private var lastRead: Date?

    private static let pageLimit = 200
    private static let maxPages = 50
    /// Every send moves the campaigns topic, so a busy workspace re-reads the names at most this often.
    private static let refreshSpacing: TimeInterval = 30

    /// A change of member, workspace or server, or losing View campaigns, drops every name already read.
    func bind(_ scope: UniboxActionScope?, readable: Bool) {
        guard scope != boundScope || readable != self.readable else { return }
        boundScope = scope
        self.readable = readable
        generation += 1
        lastRead = nil
        launched = []
        names = [:]
    }

    func name(of id: String?) -> String? {
        id.flatMap { names[$0.lowercased()] }
    }

    /// Reads every page; a failure keeps the names already shown.
    func load(_ api: APIClient) async {
        guard readable, let scope = boundScope else { return }
        generation += 1
        let gen = generation
        var read: [UniboxCampaign] = []
        var cursor: String?
        for _ in 0 ..< Self.maxPages {
            var query: [String: String?] = ["limit": String(Self.pageLimit)]
            if let cursor { query["cursor"] = cursor }
            let request = query
            guard let page: UniboxCampaignPage = try? await scope.run({ try await api.get("campaigns", query: request) }),
                  gen == generation, scope == boundScope else { return }
            read += page.data ?? []
            guard page.pagination?.hasMore == true, let next = page.pagination?.nextCursor, !next.isEmpty else { break }
            cursor = next
        }
        lastRead = .now
        let sent = read.filter(\.isLaunched)
        let ordered = sent.filter { $0.status == "active" } + sent.filter { $0.status != "active" }
        let titles = Dictionary(read.map { ($0.id.lowercased(), $0.title) }, uniquingKeysWith: { first, _ in first })
        guard ordered != launched || titles != names else { return }
        withAnimation(.snappy) {
            launched = ordered
            names = titles
        }
    }

    /// After a campaign event: one read for a burst, spaced out while a campaign is sending.
    func refreshAfterEvent(_ api: APIClient) async {
        guard readable else { return }
        let since = lastRead.map { Date.now.timeIntervalSince($0) } ?? .infinity
        try? await Task.sleep(for: .seconds(max(1.5, Self.refreshSpacing - since)))
        guard !Task.isCancelled else { return }
        await load(api)
    }
}

// MARK: - Title

extension UniboxScope {
    /// The title with a single campaign's own name in it.
    @MainActor
    func title(_ campaigns: UniboxCampaignDirectory) -> String {
        if case let .campaignSet(ids) = self, ids.count == 1, let name = campaigns.name(of: ids.first) { return name }
        return title
    }

    /// These campaigns with one added or taken out; taking out the last goes back to the Inbox.
    func togglingCampaign(_ id: String) -> UniboxScope {
        var ids: [String] = []
        if case let .campaignSet(picked) = self { ids = picked }
        let id = id.lowercased()
        if ids.contains(id) { ids.removeAll { $0 == id } } else { ids.append(id) }
        return ids.isEmpty ? .inbox : .campaigns(ids)
    }

    var pickedCampaigns: [String] {
        if case let .campaignSet(ids) = self { return ids }
        return []
    }

    /// The view already decides which campaigns it shows, so the single-campaign filter stays out of it.
    var decidesCampaign: Bool {
        switch self {
        case .campaignSet, .outsideCampaigns, .scheduled: true
        default: false
        }
    }
}

// MARK: - Filter

/// The single-campaign choice beside the sort order.
struct UniboxCampaignFilter: View {
    let campaigns: [UniboxCampaign]
    /// The chosen campaign's name, when it is known.
    let name: String?
    @Binding var selection: String?

    var body: some View {
        Menu {
            Picker("Campaign", selection: $selection) {
                Text("All campaigns").tag(String?.none)
                ForEach(campaigns) { campaign in
                    Text(campaign.title).tag(Optional(campaign.id.lowercased()))
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "megaphone")
                    .font(.caption2.weight(.semibold))
                Text(label)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(selection == nil ? WTheme.inkSecondary : WTheme.accentDeep)
            .padding(.horizontal, selection == nil ? 0 : 9)
            .padding(.vertical, selection == nil ? 0 : 4)
            .background(selection == nil ? Color.clear : WTheme.accentSoft, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(selection == nil ? "Campaign filter" : label)
        .accessibilityValue(selection == nil ? "All campaigns" : "")
    }

    private var label: String {
        guard selection != nil else { return "Campaign" }
        return name.map { "Campaign · \($0)" } ?? "Selected campaign"
    }
}

// MARK: - Row chip

/// The campaign a conversation answers, beside the sender.
struct UniboxCampaignChip: View {
    let name: String

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "megaphone")
                .font(.system(size: 9, weight: .medium))
                .accessibilityHidden(true)
            Text(name)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(WTheme.accentDeep)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(WTheme.accentSoft, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Campaign \(name)")
    }
}

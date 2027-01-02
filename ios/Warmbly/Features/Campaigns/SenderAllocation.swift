import SwiftUI

// MARK: - Model

/// How a campaign shares its senders with the others: priority, sharing mode, weight and reserved slots.
struct SenderAllocation: Equatable, Sendable {
    var priority = "normal"
    var mode = "smart"
    /// 0 is automatic: low 5, normal 10, high 20.
    var weight = 0
    /// Daily slots set aside on each sender while the mode is reserved.
    var slots = 0

    static let weights = 0...100
    static let reservable = 1...1000
    static let priorities = [("low", "Low"), ("normal", "Normal"), ("high", "High")]
    static let modes = [
        ("smart", "Smart", "Share evenly with other Smart campaigns."),
        ("weighted", "Weighted", "Take a larger or smaller share."),
        ("reserved", "Reserved", "Set aside daily slots per sender."),
    ]
    static let note = "Due follow-ups go first across campaigns. Higher priority breaks ties for new outreach."

    var label: String {
        let share = switch mode {
        case "weighted": "Weight \(weight > 0 ? weight : ["low": 5, "high": 20][priority] ?? 10)"
        case "reserved": "\(slots) reserved"
        case "smart": "Smart"
        default: mode.workspaceLabel
        }
        return "\(share) · \(priority) priority"
    }

    var issue: String? {
        if mode == "weighted", !Self.weights.contains(weight) { return "The weight is 0 to 100." }
        if mode == "reserved", !Self.reservable.contains(slots) { return "Reserve 1 to 1,000 slots a day per sender." }
        return nil
    }

    var fields: WorkspaceDocument {
        ["priority": .string(priority), "allocation_mode": .string(mode),
         "allocation_weight": .integer(weight), "reserved_slots": .integer(slots)]
    }

    var query: [String: String?] {
        ["priority": priority, "allocation_mode": mode, "allocation_weight": String(weight), "reserved_slots": String(slots)]
    }
}

extension Campaign {
    /// Nil from a server that doesn't share senders this way yet, so nothing is claimed about it.
    var allocation: SenderAllocation? {
        guard let priority, !priority.isEmpty else { return nil }
        return SenderAllocation(priority: priority, mode: allocationMode ?? "smart", weight: allocationWeight ?? 0, slots: reservedSlots ?? 0)
    }
}

// MARK: - Fields

/// Form sections that choose priority and sharing; shared by the campaign's settings and the new-campaign flow.
struct SenderAllocationFields: View {
    @Binding var value: SenderAllocation
    var disabled = false

    var body: some View {
        prioritySection
        modeSection
        if value.mode == "weighted" { weightSection }
        if value.mode == "reserved" { reservedSection }
    }

    private var prioritySection: some View {
        Section {
            Picker("Campaign priority", selection: $value.priority) {
                ForEach(Self.withCurrent(SenderAllocation.priorities, value.priority), id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.segmented)
            .disabled(disabled)
        } header: {
            Text("Campaign priority")
        } footer: {
            Text("Due follow-ups go first across campaigns. Higher priority breaks ties for new outreach and increases automatic weights.")
        }
    }

    private var modeSection: some View {
        Section("How to share a sender") {
            ForEach(SenderAllocation.modes, id: \.0) { mode, title, hint in
                modeRow(mode, title, hint)
            }
            // A mode from a newer server stays chosen until the member picks another.
            if !SenderAllocation.modes.contains(where: { $0.0 == value.mode }) {
                modeRow(value.mode, value.mode.workspaceLabel, "Set somewhere newer than this app.")
            }
        }
    }

    private func modeRow(_ mode: String, _ title: String, _ hint: String) -> some View {
        let on = value.mode == mode
        return Button {
            value.mode = mode
            if mode == "reserved", value.slots == 0 { value.slots = 1 }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(WTheme.ink)
                    Text(hint).font(.footnote).foregroundStyle(WTheme.inkSecondary)
                }
                Spacer(minLength: 8)
                if on { Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(WTheme.accent) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    private var weightSection: some View {
        Section {
            PreciseIntegerField(title: "Relative weight", state: .whole(value.weight), range: SenderAllocation.weights,
                                format: { $0 == 0 ? "Automatic" : $0.formatted() }, disabled: disabled) { new in
                if let new { value.weight = new }
            }
        } footer: {
            Text("Use 0 for automatic weights (low 5, normal 10, high 20), or enter 1 to 100. Smart has weight 10. Two campaigns with weights 70 and 30 split available slots 70% and 30% if both need them.")
        }
    }

    private var reservedSection: some View {
        Section {
            PreciseIntegerField(title: "Daily slots per sender", state: .whole(value.slots), range: SenderAllocation.reservable,
                                unit: "a day", disabled: disabled) { new in
                if let new { value.slots = new }
            }
        } footer: {
            Text("The sender sets these aside before splitting the rest. Follow-ups, sending limits and other reservations can reduce this amount.")
        }
    }

    private static func withCurrent(_ known: [(String, String)], _ current: String) -> [(String, String)] {
        known.contains { $0.0 == current } ? known : known + [(current, current.workspaceLabel)]
    }
}

// MARK: - Page

/// A campaign's priority and sharing, with what today would look like under the choice on screen.
struct CampaignAllocationPage: View {
    @Environment(AppEnvironment.self) private var env
    let campaign: Campaign
    /// Runs after the server answered a save, so the screen behind reads the campaign again.
    let saved: @MainActor () async -> Void

    private let original: SenderAllocation
    @State private var draft: SenderAllocation
    /// The member, role and workspace this page opened for; a save under any other is refused.
    @State private var openedFor: String?

    init(campaign: Campaign, saved: @escaping @MainActor () async -> Void) {
        self.campaign = campaign
        self.saved = saved
        original = campaign.allocation ?? SenderAllocation()
        _draft = State(initialValue: original)
    }

    private var canEdit: Bool { CampaignAccess(session: env.session).editCampaign }

    var body: some View {
        WorkspaceEditor("Shared senders", valid: canEdit && draft != original && draft.issue == nil, save: save) {
            SenderAllocationFields(value: $draft, disabled: !canEdit)
            Section("If this campaign runs today") {
                CampaignCapacityForecast(campaignID: campaign.id, settings: draft)
            }
        }
        .readableMargins()
        .onAppear { if openedFor == nil { openedFor = env.session.shellIdentity } }
    }

    private func save() async throws {
        guard openedFor == env.session.shellIdentity, canEdit else { throw WorkspaceIssue(WorkspaceAsk<Void>.outdated) }
        let wanted = draft
        let answer = try await env.api.change(.patch, "campaigns/\(campaign.id)", wanted.fields).record
        await saved()
        // An older server drops these fields without an error, so the answer has to name them.
        guard wanted.fields.allSatisfy({ answer[$0.key] == $0.value }) else {
            throw WorkspaceIssue("The server did not save the sender allocation. Try again in a few minutes.")
        }
    }
}

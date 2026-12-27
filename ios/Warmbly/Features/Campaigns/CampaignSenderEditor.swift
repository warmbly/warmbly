import SwiftUI

struct CampaignSenderEditor: View {
    @Environment(AppEnvironment.self) private var env
    let detail: CampaignDetailStore
    let store: CampaignSendersStore
    private let baseline: [CampaignSender]
    @State private var senders: [CampaignSender]
    @State private var strategy: String
    @State private var rotation: String
    @State private var tags: [String]
    @State private var names: [String: String]
    @State private var committed = false

    init(detail: CampaignDetailStore, store: CampaignSendersStore) {
        self.detail = detail
        self.store = store
        baseline = store.senders
        _senders = State(initialValue: store.senders)
        _strategy = State(initialValue: detail.campaign.senderStrategy ?? "tags")
        _rotation = State(initialValue: detail.campaign.rotationMode ?? "weighted")
        _tags = State(initialValue: detail.campaign.emailTags ?? [])
        _names = State(initialValue: store.addresses.compactMapValues(\.email))
    }

    private var selection: Binding<[String]> {
        Binding(get: { senders.map(\.id) }, set: { ids in
            senders = ids.map { id in
                senders.first { $0.id == id } ?? baseline.first { $0.id == id }
                    ?? CampaignSender(emailAccountID: id, weight: 1, enabled: true)
            }
        })
    }

    private var confirmation: String? {
        if strategy == "tags", tags.isEmpty, senders.isEmpty {
            return "With no tags or explicit senders, all active mailboxes may send for this campaign. Continue?"
        }
        if detail.campaign.canPause { return "Change the sender pool for this running campaign?" }
        if strategy == "explicit", senders.isEmpty { return "Remove all explicit senders?" }
        return nil
    }

    var body: some View {
        WorkspaceEditor("Manage senders", confirmation: confirmation, save: save) {
            Section {
                Picker("Strategy", selection: $strategy) {
                    Text("Mailboxes").tag("explicit")
                    Text("Tags").tag("tags")
                }
                Picker("Rotation", selection: $rotation) {
                    Text("Weighted").tag("weighted")
                    Text("Round robin").tag("round_robin")
                    Text("Least recently used").tag("least_recently_used")
                }
                WorkspaceSelection(title: "Mailbox tags", source: .tags, multiple: true, selected: $tags)
            } footer: {
                Text("If the list is empty, the campaign can use matching tagged mailboxes. With the Tags strategy and no tags, every active mailbox is eligible.")
            }
            Section("Explicit mailboxes") {
                NavigationLink {
                    WorkspacePicker(title: "Mailboxes", source: .mailboxes, multiple: true, selected: selection, names: $names)
                } label: {
                    LabeledContent("Choose mailboxes", value: "\(senders.count)")
                }
                ForEach($senders) { $sender in
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(names[sender.id] ?? sender.id, isOn: Binding(
                            get: { sender.enabled ?? true }, set: { sender.enabled = $0 }
                        ))
                        if rotation == "weighted" {
                            Stepper("Weight ×\(sender.weight ?? 1)", value: Binding(
                                get: { sender.weight ?? 1 }, set: { sender.weight = $0 }
                            ), in: 1...100)
                            .font(.subheadline)
                        }
                    }
                    .swipeActions {
                        Button("Remove", role: .destructive) { senders.removeAll { $0.id == sender.id } }
                    }
                }
            }
            .disabled(committed)
        }
    }

    private func pool(_ list: [CampaignSender]) -> [WorkspaceDocument] {
        list.sorted { $0.id < $1.id }.map {
            ["email_account_id": .string($0.id), "enabled": .bool($0.enabled ?? true), "weight": .integer($0.weight ?? 1)]
        }
    }

    private func save() async throws {
        let path = "campaigns/\(detail.campaign.id)"
        if !committed, pool(senders) != pool(baseline) {
            let fresh: CampaignSendersPage = try await env.api.get("\(path)/senders")
            guard pool(fresh.data ?? []) == pool(baseline) else {
                throw WorkspaceIssue("The sender list changed. Reopen it before replacing the list.")
            }
            try await env.api.change(.put, "\(path)/senders", ["senders": .records(pool(senders))])
            committed = true
            await store.load(env.api, campaignID: detail.campaign.id)
        }
        var changes: WorkspaceDocument = [:]
        if strategy != detail.campaign.senderStrategy { changes["sender_strategy"] = .string(strategy) }
        if rotation != detail.campaign.rotationMode { changes["rotation_mode"] = .string(rotation) }
        if tags != detail.campaign.emailTags ?? [] { changes["email_tags"] = .strings(tags) }
        if !changes.isEmpty {
            do {
                try await env.api.change(.patch, path, changes)
                await detail.refresh(env.api)
            } catch {
                if committed { throw WorkspaceIssue("The mailbox list was saved. Retry to finish saving the strategy. \(error.localizedDescription)") }
                throw error
            }
        }
    }
}

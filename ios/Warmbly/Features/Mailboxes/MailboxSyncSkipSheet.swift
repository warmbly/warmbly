import Foundation
import SwiftUI

/// IMAP folders sync skips (`PUT /emails/:id/sync`); offers only skippable folders, keeps unlisted stored ones, sends only this member's changes.
struct MailboxSyncSkipSheet: View {
    let store: MailboxDetailStore

    @Environment(AppEnvironment.self) private var env
    @State private var skipped: [String]
    @State private var draft = ""
    @State private var draftProblem: String?
    private let original: [String]
    private let listed: [String]

    init(store: MailboxDetailStore) {
        self.store = store
        let stored = store.sync?.skipFolders ?? []
        original = stored
        listed = store.sync?.skippableFolders ?? []
        _skipped = State(initialValue: stored)
    }

    /// Listed folders first, then stored names the listing doesn't have (already skipped, or not seen yet).
    private var rows: [String] {
        listed + skipped.filter { !MailboxSkipFolderRules.contains(listed, $0) }
    }

    private var adding: [String] { skipped.filter { !MailboxSkipFolderRules.contains(original, $0) } }
    private var removing: [String] { original.filter { !MailboxSkipFolderRules.contains(skipped, $0) } }
    private var changed: Bool { !adding.isEmpty || !removing.isEmpty }
    private var mayEdit: Bool { env.session.canAct(.manageEmails) && store.access.manage }

    private var confirmation: String? {
        guard !adding.isEmpty else { return nil }
        let names = adding.map { "\"\($0)\"" }.joined(separator: ", ")
        return "Stop syncing \(names)? Mail already imported from \(adding.count == 1 ? "it" : "them") is removed from Warmbly. It stays in your mailbox and isn't imported again if you turn \(adding.count == 1 ? "the folder" : "them") back on."
    }

    var body: some View {
        NavigationStack {
            WorkspaceEditor("Folders not synced", valid: changed && mayEdit && skipped.count <= MailboxSkipFolderRules.maxFolders,
                            confirmation: confirmation, save: {
                try await store.changeSkipFolders(env.api, adding: adding, removing: removing)
            }) {
                if !mayEdit {
                    Section { MailboxNote(text: "Your role can't change which folders sync.", symbol: "lock") }
                }
                Section {
                    if rows.isEmpty {
                        Text("The mail server hasn't listed any folders that can be skipped.")
                            .foregroundStyle(WTheme.inkSecondary)
                    }
                    ForEach(rows, id: \.self) { name in
                        Toggle(isOn: Binding(
                            get: { !MailboxSkipFolderRules.contains(skipped, name) },
                            set: { sync in
                                if sync {
                                    skipped.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
                                } else if !MailboxSkipFolderRules.contains(skipped, name) {
                                    skipped.append(name)
                                }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(name).lineLimit(2)
                                if !MailboxSkipFolderRules.contains(listed, name) {
                                    Text("Not in the server's last listing").font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary)
                                }
                            }
                        }
                        .tint(WTheme.accent)
                        .disabled(!mayEdit)
                    }
                } header: {
                    Text("Synced")
                } footer: {
                    Text("Switch a folder off when another tool fills it, such as a second warmup service. Mail already imported from it is removed. Inbox, sent, drafts, spam, trash and archive always sync.")
                }
                Section {
                    HStack(spacing: 8) {
                        TextField("Folder name as the server lists it", text: $draft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit(add)
                        Button("Skip", action: add)
                            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    .frame(minHeight: 44)
                    .disabled(!mayEdit)
                    if let draftProblem {
                        Text(draftProblem).font(.system(size: 13)).foregroundStyle(WTheme.negative)
                    }
                } header: {
                    Text("Another folder")
                } footer: {
                    Text("For a folder not listed yet. Up to \(MailboxSkipFolderRules.maxFolders) folders, each covering its subfolders.\(skipped.count > MailboxSkipFolderRules.maxFolders ? " Turn some back on to save." : "")")
                }
            }
            .mailboxSheetCancel()
        }
    }

    private func add() {
        let name = draft.trimmingCharacters(in: .whitespaces)
        if let problem = MailboxSkipFolderRules.problem(name) {
            draftProblem = problem
            return
        }
        draftProblem = nil
        draft = ""
        if !MailboxSkipFolderRules.contains(skipped, name) { skipped.append(name) }
    }
}

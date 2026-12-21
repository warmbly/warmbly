import Foundation
import SwiftUI

/// The finder's remembered choices on this device, one entry per server, member and workspace.
enum SocialFinderPrefsStore {
    /// Nil while no workspace is open, so nothing is read or written for nobody.
    @MainActor static func scope(_ env: AppEnvironment) -> String? {
        guard let owner = env.session.workspaceOwner else { return nil }
        return "social.finder.prefs|\(AppConfig.serverOrigin)|\(owner.userID)|\(owner.orgID)"
    }

    static func read(_ key: String) -> SocialFinderRules.Preferences {
        guard let data = UserDefaults.standard.data(forKey: key),
              let prefs = try? JSONDecoder().decode(SocialFinderRules.Preferences.self, from: data) else { return .init() }
        return prefs
    }

    static func update(_ key: String, _ change: (inout SocialFinderRules.Preferences) -> Void) {
        var prefs = read(key)
        change(&prefs)
        if prefs == .init() {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func clear(_ key: String) { UserDefaults.standard.removeObject(forKey: key) }
}

/// How the account for a search was chosen: never switched silently once the member chose it.
enum SocialFinderAccountOrigin: Equatable {
    /// Any eligible account; the server picks.
    case any
    /// The account remembered from an earlier search; replaced, with a notice, when it can't run this source.
    case restored
    /// Chosen in this search or the one it was prepared from.
    case chosen
}

/// What the app knows about the chosen account before a search. The server stays the authority either way.
enum SocialFinderAccountCheck: Equatable {
    /// Not confirmed here (no access to the list, not read yet, or not listed); the server decides when searching.
    case unconfirmed(String?)
    case ready
    /// The chosen account can't run this source, so Search waits for another choice.
    case blocked(String)

    var block: String? {
        if case .blocked(let why) = self { return why }
        return nil
    }
}

/// The LinkedIn account a search runs on, with status, licences and allowance from `GET /social/accounts`; roles that can't read it let the server pick.
struct SocialFinderAccountControl: View {
    @Environment(AppEnvironment.self) private var env
    let source: String
    let product: WorkspaceDocument
    @Binding var selection: String
    @Binding var origin: SocialFinderAccountOrigin
    @Binding var check: SocialFinderAccountCheck
    /// Bumped after a page arrives so today's allowance is read again.
    let refresh: Int
    /// Called with the member's own choice, so it can be remembered.
    let onPick: (String) -> Void

    @State private var accounts: [SocialFinderRules.FinderAccount] = []
    @State private var names: [String: String] = [:]
    @State private var loaded: Loaded = .loading
    @State private var readScope: ReadScope?
    @State private var notice: String?

    private enum Loaded { case loading, complete, partial, failed }

    /// Who and where the listed accounts were read for.
    private struct ReadScope: Equatable {
        let owner: WorkspaceOwner?
        let access: String
        let server: String
    }

    private struct ReadKey: Equatable {
        let scope: ReadScope
        let refresh: Int
        let allowed: Bool
    }

    private var currentScope: ReadScope {
        ReadScope(owner: env.session.workspaceOwner, access: env.session.shellIdentity, server: AppConfig.serverOrigin)
    }

    private var allowed: Bool { env.session.can(.manageEmails) }

    private var licence: String { SocialFinderRules.requiredLicence(source: source, product: product) }

    var body: some View {
        Group {
            if allowed {
                picker
                summary
            } else {
                Label("Warmbly picks an eligible connected LinkedIn account for each search. Your role can't view the workspace's accounts, so the one that answered is shown with the results.",
                      systemImage: "person.badge.key")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let notice {
                Label(notice, systemImage: "info.circle").font(.footnote)
            }
        }
        .task(id: ReadKey(scope: currentScope, refresh: refresh, allowed: allowed)) { await load() }
        .onChange(of: selection) { recheck() }
        .onChange(of: source) { recheck() }
    }

    // MARK: Picker

    @ViewBuilder private var picker: some View {
        Picker("Search with", selection: Binding(get: { selection }, set: { pick($0) })) {
            Text("Any eligible account").tag("")
            ForEach(accounts) { account in
                Text(optionLabel(account)).tag(account.id)
            }
            // A choice the last read didn't include stays chosen, under the name it was last seen with.
            if !selection.isEmpty && !accounts.contains(where: { $0.id == selection }) {
                Text(names[selection] ?? "Selected account").tag(selection)
            }
        }
    }

    private func optionLabel(_ account: SocialFinderRules.FinderAccount) -> String {
        if SocialFinderRules.unavailable(account, source: source, product: product) != nil { return account.name + " · Unavailable" }
        if let left = account.left { return account.name + " · \(left) left today" }
        return account.name
    }

    private func pick(_ id: String) {
        guard id != selection else { return }
        selection = id
        origin = id.isEmpty ? .any : .chosen
        notice = nil
        onPick(id)
    }

    // MARK: Summary

    @ViewBuilder private var summary: some View {
        if selection.isEmpty {
            anySummary
        } else if let account = accounts.first(where: { $0.id == selection }) {
            accountSummary(account)
        } else {
            switch loaded {
            case .loading:
                Text("Checking this account…").font(.footnote).foregroundStyle(.secondary)
            case .complete:
                Text("This account is no longer connected to this workspace.").font(.footnote).foregroundStyle(WTheme.negative)
            case .partial, .failed:
                Text("This account couldn't be confirmed here. The server checks it when you search.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        if loaded == .partial {
            Text("Only the first \(accounts.count) LinkedIn accounts are listed, so others may also be able to run this search.")
                .font(.footnote).foregroundStyle(.secondary)
        } else if loaded == .failed {
            Text(accounts.isEmpty
                 ? "Accounts couldn't be loaded. You can still search; the server picks or checks the account."
                 : "Accounts couldn't be refreshed, so their status and allowance may be out of date.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if !accounts.isEmpty {
            DisclosureGroup("Accounts for this search") {
                ForEach(accounts) { account in accountRow(account) }
            }
        }
    }

    @ViewBuilder private var anySummary: some View {
        let pool = SocialFinderRules.pool(accounts, source: source, product: product)
        let needs = licence.isEmpty ? "" : " with \(SocialFinderRules.licenceName(licence))"
        switch loaded {
        case .loading where accounts.isEmpty:
            Text("Checking which accounts can run this search…").font(.footnote).foregroundStyle(.secondary)
        default:
            if pool.eligible > 0 {
                VStack(alignment: .leading, spacing: 2) {
                    Text("The server picks one of \(pool.eligible) active \(pool.eligible == 1 ? "account" : "accounts")\(needs) for each search, and later pages stay on the account that answered first.")
                    if pool.reporting > 0 {
                        Text("\(pool.left.formatted()) of \(pool.limit.formatted()) searches left today"
                             + (pool.reporting < pool.eligible ? " on the \(pool.reporting) that report usage." : "."))
                    }
                }
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            } else if !accounts.isEmpty || loaded == .complete {
                Text(accounts.isEmpty
                     ? "No LinkedIn account is connected to this workspace, so the server will refuse this search."
                     : "None of the listed accounts can run this search right now\(licence.isEmpty ? "" : " (it needs \(SocialFinderRules.licenceName(licence)))"). Open “Accounts for this search” to see why. The server checks again when you search.")
                    .font(.footnote).foregroundStyle(WTheme.negative)
            }
        }
    }

    @ViewBuilder private func accountSummary(_ account: SocialFinderRules.FinderAccount) -> some View {
        let why = SocialFinderRules.unavailable(account, source: source, product: product)
        LabeledContent("Status", value: SocialFinderRules.statusLabel(account.status))
        LabeledContent("Licences", value: account.licences.isEmpty ? "None reported" : account.licences.map(SocialFinderRules.licenceName).joined(separator: ", "))
        allowance(account)
        if let why {
            Text(why).font(.footnote).foregroundStyle(WTheme.negative)
        } else if SocialFinderRules.spent(account, source: source) {
            Text("Today's search allowance looks used up, so LinkedIn may refuse this search until it resets.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func allowance(_ account: SocialFinderRules.FinderAccount) -> some View {
        if let used = account.used, let limit = account.limit {
            LabeledContent("Searches today", value: "\(used.formatted()) of \(limit.formatted()) used")
        } else if let limit = account.limit {
            LabeledContent("Daily search limit", value: limit.formatted())
        }
    }

    @ViewBuilder private func accountRow(_ account: SocialFinderRules.FinderAccount) -> some View {
        let why = SocialFinderRules.unavailable(account, source: source, product: product)
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(account.name).font(.subheadline.weight(.medium))
                Spacer(minLength: 8)
                Text(why == nil ? "Can search" : "Unavailable").font(.caption).foregroundStyle(why == nil ? WTheme.accentDeep : WTheme.negative)
            }
            Text(SocialFinderRules.statusLabel(account.status)
                 + (account.licences.isEmpty ? "" : " · " + account.licences.map(SocialFinderRules.licenceName).joined(separator: ", ")))
                .font(.caption).foregroundStyle(.secondary)
            if let why {
                Text(why).font(.caption).foregroundStyle(.secondary)
            } else if let left = account.left, let limit = account.limit {
                Text("\(left.formatted()) of \(limit.formatted()) searches left today").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: Reading

    private func load() async {
        let scope = currentScope
        guard let owner = scope.owner, allowed else {
            accounts = []; names = [:]; readScope = nil; loaded = .complete
            if !allowed && !selection.isEmpty { selection = ""; origin = .any }
            recheck()
            return
        }
        if readScope != scope {
            // Another member, workspace, access or server: nothing read for the last one is shown.
            accounts = []; names = [:]; readScope = scope; loaded = .loading
        }
        let identity = await env.api.identity
        do {
            let read = try await WorkspaceContext.$owner.withValue(owner) {
                try await WorkspaceQuery("social/accounts", query: ["limit": "100"]).fetchEvery(env.api)
            }
            guard !Task.isCancelled, currentScope == scope, await env.api.identity == identity else { return }
            accounts = read.rows
                .filter { $0.text("status") != "removed" && $0.text("channel", "linkedin") == "linkedin" }
                .map(SocialFinderRules.FinderAccount.init)
            var known = names
            for account in accounts { known[account.id] = account.name }
            names = known
            loaded = read.complete ? .complete : .partial
        } catch {
            guard !Task.isCancelled, currentScope == scope else { return }
            loaded = .failed
        }
        recheck()
    }

    /// Gates Search on the current choice; a remembered account that can't run this source falls back to any eligible one, saying so.
    private func recheck() {
        guard allowed else { check = .unconfirmed(nil); return }
        if selection.isEmpty {
            check = loaded == .loading ? .unconfirmed(nil) : .ready
            return
        }
        if let account = accounts.first(where: { $0.id == selection }) {
            guard let why = SocialFinderRules.unavailable(account, source: source, product: product) else {
                check = .ready
                return
            }
            if origin == .restored {
                notice = "\(account.name), your last-used account, can't run this search. \(why) Any eligible account is selected instead; nothing has been searched."
                replaceRestored()
            } else {
                check = .blocked("\(account.name) can't run this search. \(why) Choose another account or Any eligible account.")
            }
            return
        }
        switch loaded {
        case .complete:
            if origin == .restored {
                notice = "Your last-used account is no longer connected, so Any eligible account is selected. Nothing has been searched."
                replaceRestored()
            } else {
                check = .blocked("The chosen account is no longer connected to this workspace. Choose another account or Any eligible account.")
            }
        case .loading, .partial, .failed:
            check = .unconfirmed("This account couldn't be confirmed here. The server checks it when you search.")
        }
    }

    private func replaceRestored() {
        origin = .any
        selection = ""
        check = .ready
    }
}

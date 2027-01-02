import SwiftUI

// Role-aware search over everything openable, reusing the shell's gates, `HubAccess` and `WorkspaceTool.available`.

// MARK: - Shell hooks

/// What the shell lets search do. Set once by `MainTabView`; anywhere else it opens nothing.
struct CommandShell {
    /// Whether the shell shows `tab` for this member on this device.
    var allows: @MainActor (AppTab) -> Bool = { _ in false }
    var select: @MainActor (AppTab) -> Void = { _ in }
    /// Nil when this member cannot use Remie.
    var openAssistant: (@MainActor () -> Void)?
    /// Nil outside the shell; opens the search sheet.
    var openSearch: (@MainActor () -> Void)?
}

extension EnvironmentValues {
    @Entry var commandShell = CommandShell()
}

// MARK: - Items

/// A page the shell or a cover already shows.
enum CommandPage: CaseIterable, Hashable {
    case home, inbox, campaigns, contacts, mailboxes, analytics, deals, tasks, meetings, templates, team, activity

    var tab: AppTab {
        switch self {
        case .home: .home
        case .inbox: .inbox
        case .campaigns: .campaigns
        case .contacts: .contacts
        case .mailboxes: .mailboxes
        case .analytics: .analytics
        case .deals: .deals
        case .tasks: .tasks
        case .meetings: .meetings
        case .templates: .templates
        case .team: .team
        case .activity: .activity
        }
    }

    /// Where it opens when the shell has no tab for it here (an iPhone): the cover or settings page the hub uses.
    var fallback: Fallback? {
        switch self {
        case .home, .inbox, .campaigns, .contacts: nil
        case .mailboxes: .cover(.mailboxes, .mailboxes)
        case .analytics: .cover(.analytics, .analytics)
        case .deals: .cover(.deals, .deals)
        case .tasks: .cover(.tasks, .tasks)
        case .meetings: .cover(.meetings, .meetings)
        case .templates: .settings(.templates)
        case .team: .settings(.team)
        case .activity: .settings(.activity)
        }
    }

    enum Fallback {
        /// A hub cover, opened through the router's route for it.
        case cover(SettingsCover, AppRoute)
        case settings(SettingsDestination)
    }

    var info: (title: String, detail: String, symbol: String, keywords: String) {
        switch self {
        case .home: ("Home", "Workspace pulse and mailbox health", "house", "dashboard overview start")
        case .inbox: ("Inbox", "Replies across every mailbox", "tray", "unibox messages conversations replies mail")
        case .campaigns: ("Campaigns", "Sequences, leads and sending", "paperplane", "sequence outreach send")
        case .contacts: ("Contacts", "People, companies and lists", "person.2", "leads people companies audience")
        case .mailboxes: ("Mailboxes", "Connected accounts, warmup and health", "envelope", "mailbox manager accounts warmup senders email")
        case .analytics: ("Analytics", "Sends, opens, replies and trends", "chart.bar", "stats metrics reports performance")
        case .deals: ("Deals", "Open pipeline and values", "briefcase", "crm opportunities pipeline sales")
        case .tasks: ("Tasks", "Follow-ups and overdue work", "checklist", "crm todo follow up")
        case .meetings: ("Meetings", "Booked and upcoming calls", "calendar", "crm calendar booking calls")
        case .templates: ("Templates", "Email copy library", "doc.on.doc", "copy snippets library")
        case .team: ("Teams and roles", "Members, invitations, roles and teams", "person.3", "members people permissions invite users")
        case .activity: ("Activity", "Audit log, last 90 days", "clock.arrow.circlepath", "audit log history events")
        }
    }
}

/// Your own settings, opened through the router like a settings link.
enum CommandSetting: CaseIterable, Hashable {
    case profile, notifications, security, invitations, privacy, billing, limits

    var destination: SettingsDestination {
        switch self {
        case .profile: .profile
        case .notifications: .notifications
        case .security: .security
        case .invitations: .invitations
        case .privacy: .privacy
        case .billing: .billing
        case .limits: .limits
        }
    }

    var info: (title: String, detail: String, symbol: String, keywords: String) {
        switch self {
        case .profile: ("Profile", "Name, password and devices", "person.crop.circle", "account name avatar password devices sessions")
        case .notifications: ("Notifications", "Your feed and how you are told", "bell", "alerts push email digest preferences")
        case .security: ("Security", "Two-factor, passkeys and sign-in", "lock.shield", "2fa two factor passkey mfa sign in")
        case .invitations: ("Invitations", "Workspaces waiting for you", "envelope.open", "invites join workspace")
        case .privacy: ("Privacy and AI", "AI permission, policies and support", "hand.raised", "privacy policy terms ai consent data support help contact")
        case .billing: ("Billing", "Plan, usage and invoices (view only)", "creditcard", "plan subscription invoices usage trial")
        case .limits: ("Limits", "Workspace usage and increase requests", "gauge.with.dots.needle.33percent", "limits usage quota allowance increase request mailboxes contacts")
        }
    }
}

/// One thing search can open.
enum CommandItem: Hashable, Identifiable {
    case page(CommandPage)
    /// The analytics browser on its Deliverability section, opened through the router as a cover.
    case deliverability
    case tool(WorkspaceTool)
    case setting(CommandSetting)
    case appearance
    case agency
    case assistant
    case tour
    case shortcuts

    var id: Self { self }

    var title: String { info.title }
    var detail: String { info.detail }
    var symbol: String { info.symbol }

    private var info: (title: String, detail: String, symbol: String, keywords: String) {
        switch self {
        case let .page(page): page.info
        case .deliverability: ("Deliverability", "Score, bounces, complaints and placement", "checkmark.shield", "analytics spam bounce complaint placement inbox reputation score seed")
        case let .tool(tool): (tool.title, tool.detail, tool.symbol, tool.group.rawValue + " " + tool.keywords)
        case let .setting(setting): setting.info
        case .appearance: ("Appearance", "Light, dark or automatic", "circle.lefthalf.filled", "theme dark mode light")
        case .agency: ("Agency", "Clients, staff and client views", "building.2.crop.circle", "clients reseller partner view as client")
        case .assistant: ("Ask Remie", "The workspace assistant", "sparkle", "ai assistant chat help remie")
        case .tour: ("Product tour", "Find your way around the app", "play.circle", "help guide onboarding walkthrough")
        case .shortcuts: ("Keyboard shortcuts", "What works with a hardware keyboard", "keyboard", "keys hotkeys command")
        }
    }

    var color: Color {
        switch self {
        case let .tool(tool): tool.group.color
        case .page, .deliverability: WTheme.accentDeep
        case .setting(.billing): SettingsPalette.billing
        case .setting: SettingsPalette.security
        case .appearance: SettingsPalette.appearance
        case .agency: SettingsPalette.agency
        case .assistant: WTheme.special
        case .tour, .shortcuts: WTheme.inkSecondary
        }
    }

    /// Opened inside search's own stack, with its back control; everything else closes search and opens where it lives.
    var pushes: Bool {
        switch self {
        case .tool, .appearance, .shortcuts: true
        default: false
        }
    }

    /// Every query word appears in the title, line or keywords, ignoring case and accents.
    func matches(_ words: [String]) -> Bool {
        let haystack = (info.title + " " + info.detail + " " + info.keywords)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return words.allSatisfy { haystack.contains($0) }
    }

    /// The query as words to match.
    static func words(_ query: String) -> [String] {
        query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
    }
}

// MARK: - Access and opening

/// Reads each item's gate from where the app already keeps it, so search never shows what the member cannot open.
@MainActor
struct CommandCatalog {
    let env: AppEnvironment
    let shell: CommandShell

    private var hub: HubAccess { HubAccess(env) }

    func allows(_ item: CommandItem) -> Bool {
        let session = env.session
        switch item {
        case let .page(page):
            if shell.allows(page.tab) { return true }
            switch page.fallback {
            case let .cover(cover, route): return hub.allows(cover) && route.allowed(env)
            case let .settings(destination): return hub.allows(destination)
            case nil: return false
            }
        case .deliverability: return AppRoute.deliverability.allowed(env)
        case let .tool(tool): return tool.available(session)
        case let .setting(setting): return hub.allows(setting.destination)
        case .appearance, .shortcuts, .agency: return true
        case .assistant: return shell.openAssistant != nil
        // The tour is for the full workspace, as from the tools hub.
        case .tour: return !session.restricted
        }
    }

    /// Everything this member can open, in reading order: pages, tools, then the account.
    var all: [CommandItem] {
        var items: [CommandItem] = CommandPage.allCases.map(CommandItem.page) + [.deliverability]
        // A tool that is the same screen as a page above is listed once, as the page.
        let shown = Set(CommandPage.allCases.filter { allows(.page($0)) })
        items += WorkspaceTool.allCases.filter { tool in
            switch tool {
            case .team: !shown.contains(.team)
            case .templates: !shown.contains(.templates)
            // Agency is listed once, below, opened where it lives.
            case .agency: false
            default: true
            }
        }.map(CommandItem.tool)
        items += [.agency, .assistant]
        items += CommandSetting.allCases.map(CommandItem.setting)
        items += [.appearance, .tour, .shortcuts]
        return items.filter(allows)
    }

    /// The short list shown before anything is typed.
    var suggested: [CommandItem] {
        let pages: [CommandItem] = CommandPage.allCases.map(CommandItem.page)
        let account: [CommandItem] = [.setting(.notifications), .setting(.profile), .assistant, .shortcuts]
        return (pages + account).filter(allows)
    }

    func results(_ query: String) -> [CommandItem] {
        let words = CommandItem.words(query)
        guard !words.isEmpty else { return suggested }
        let matched = all.filter { $0.matches(words) }
        // Titles that start with the query come first; otherwise the catalogue's order stands.
        let first = words[0]
        func leads(_ item: CommandItem) -> Bool {
            item.title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).hasPrefix(first)
        }
        return matched.filter(leads) + matched.filter { !leads($0) }
    }

    /// Opens an item that does not push. `close` runs first, so what opens lands on the surface underneath.
    func open(_ item: CommandItem, router: AppRouter, close: (() -> Void)?) {
        // Access may have changed since the row was drawn.
        guard allows(item), !item.pushes else { return }
        close?()
        switch item {
        case let .page(page):
            if shell.allows(page.tab) {
                shell.select(page.tab)
            } else {
                switch page.fallback {
                case let .cover(_, route): router.open(route)
                case let .settings(destination): router.open(.settings(destination))
                case nil: break
                }
            }
        case .deliverability:
            router.open(.deliverability)
        case let .setting(setting):
            router.open(.settings(setting.destination))
        case .agency:
            router.open(.agency)
        case .assistant:
            shell.openAssistant?()
        case .tour:
            env.session.productTourOpen = true
        case .tool, .appearance, .shortcuts:
            break
        }
    }
}

// MARK: - Views

/// The results for a query, as rows: pushed items are navigation links, the rest close search and open in place.
struct CommandResultsSection: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router
    @Environment(\.commandShell) private var shell
    let items: [CommandItem]
    let title: String?
    let close: (() -> Void)?

    var body: some View {
        let catalog = CommandCatalog(env: env, shell: shell)
        Section {
            ForEach(items) { item in
                if item.pushes {
                    NavigationLink(value: item) { row(item) }
                } else {
                    Button { catalog.open(item, router: router, close: close) } label: { row(item) }
                        .buttonStyle(.borderless)
                }
            }
        } header: {
            if let title { Text(title) }
        }
    }

    private func row(_ item: CommandItem) -> some View {
        WorkspaceRow(item.title, item.detail, symbol: item.symbol, color: item.color)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityHint(item.pushes ? "Opens here" : "Closes search and opens it")
    }
}

/// Where a pushed result lands; anything the member lost meanwhile says so instead of loading.
struct CommandPushedDestination: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.commandShell) private var shell
    let item: CommandItem

    var body: some View {
        if CommandCatalog(env: env, shell: shell).allows(item) {
            switch item {
            case let .tool(tool): tool.destination
            case .appearance: AppearanceSettingsPage()
            case .shortcuts: KeyboardShortcutsView()
            default: EmptyView()
            }
        } else {
            ContentUnavailableView("Access changed", systemImage: "lock",
                                   description: Text("Your roles in this workspace no longer include this page."))
        }
    }
}

/// Command-K search with its own stack; Close and Escape leave, Return opens the top result.
struct CommandSearchSheet: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(AppRouter.self) private var router
    @Environment(\.commandShell) private var shell
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var searching = true
    @State private var path: [CommandItem] = []

    var body: some View {
        let catalog = CommandCatalog(env: env, shell: shell)
        let results = catalog.results(query)
        NavigationStack(path: $path) {
            List {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    CommandResultsSection(items: results, title: "Go to", close: { dismiss() })
                } else if !results.isEmpty {
                    CommandResultsSection(items: results, title: nil, close: { dismiss() })
                }
            }
            .overlay {
                if !query.trimmingCharacters(in: .whitespaces).isEmpty, results.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Pages, tools and settings")
            .onSubmit(of: .search) {
                // Return opens the top result; it only ever navigates.
                guard let first = results.first else { return }
                if first.pushes { path.append(first) } else { catalog.open(first, router: router, close: { dismiss() }) }
            }
            .navigationDestination(for: CommandItem.self) { item in
                CommandPushedDestination(item: item)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        // A switch or role change mid-search: what is open re-checks itself; the stack keeps only what is still allowed.
        .onChange(of: env.session.shellIdentity) { _, _ in
            if let index = path.firstIndex(where: { !catalog.allows($0) }) { path.removeSubrange(index...) }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

/// The keyboard shortcuts that work in this app, for this member, today.
struct KeyboardShortcutsView: View {
    @Environment(\.commandShell) private var shell

    var body: some View {
        List {
            Section("Anywhere") {
                key("Search pages, tools and settings", "\u{2318}K")
                key("Go to a tab, in bar order", "\u{2318}1 \u{2013} \u{2318}9")
                if shell.openAssistant != nil { key("Ask Remie", "\u{2318}J") }
                if ShellLayout.isPad { key("Show or hide the sidebar", "\u{2303}\u{2318}S") }
                key("The screen's main action, such as New message", "\u{2318}N")
                key("Close a sheet or search", "Esc")
            }
            Section("Inbox") {
                key("Reply to the newest message", "\u{2318}R")
                key("Archive", "\u{2303}\u{2318}A")
                key("Delete", "\u{2318}\u{232B}")
                key("Mark unread", "\u{21E7}\u{2318}U")
            }
            Section {
                key("Send", "\u{2318}\u{21A9}")
            } header: {
                Text("Writing")
            } footer: {
                Text("Send works only inside the editor you are writing in.")
            }
            Section("Builders") {
                key("Save", "\u{2318}S")
                key("Undo", "\u{2318}Z")
                key("Redo", "\u{21E7}\u{2318}Z")
                key("Zoom in, out or to fit", "\u{2318}= \u{2318}- \u{2318}0")
            }
        }
        .navigationTitle("Keyboard shortcuts")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func key(_ action: String, _ keys: String) -> some View {
        LabeledContent {
            Text(keys)
                .font(.body.monospaced())
                .foregroundStyle(WTheme.inkSecondary)
        } label: {
            Text(action)
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
    }
}

import Combine
import SwiftUI
import UIKit

enum AppTab: String, Hashable {
    case home, inbox, campaigns, contacts, more
    /// Sidebar destinations on iPad; on iPhone these open from the settings hub.
    case deals, tasks, meetings, mailboxes, analytics, templates, team, activity, assistant, tools

    /// Reached from the iPad sidebar only.
    var isSidebarOnly: Bool {
        switch self {
        case .home, .inbox, .campaigns, .contacts, .more: false
        default: true
        }
    }
}

extension AppTab {
    /// The tab to open on launch: Home, or WARMBLY_DEBUG_TAB in scripted debug runs.
    static var launchTab: AppTab {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_TAB"], let tab = AppTab(rawValue: raw) {
            return tab
        }
        #endif
        return .home
    }
}

/// Home is the workspace pulse and the front door to mailboxes/analytics;
/// Inbox carries the unread badge. Tabs the member lacks permission for are
/// hidden, like the web sidebar. The system tab bar is always hidden: the app
/// draws `AppSidebar` as the first column of a wide iPad window (holding the
/// CRM and workspace pages too), `WTabRail` in iPhone Duo's side strip, and
/// `WTabBar` along the bottom everywhere else.
struct MainTabView: View {
    @Environment(AppEnvironment.self) private var env
    @State private var selection: AppTab = .launchTab
    @State private var tabBar = TabBarState()
    /// The open workspace's standing; the shell is rebuilt per member and workspace, so it never carries another's.
    @State private var workspaceStatus = WorkspaceStatusStore()
    @State private var showAssistant = false
    /// Search over pages, tools and settings (Command-K, or a search button).
    @State private var showSearch = false
    @State private var assistantResource: String?
    @State private var systemBarEdge: HorizontalEdge? = VerticalBarEdgeReader.current()
    @AppStorage("ipad_sidebar_hidden") private var sidebarHidden = false

    /// A restricted member reaches only scope-aware surfaces (`accessScope.ts`): campaigns, inbox, analytics, own account.
    private var restricted: Bool { env.session.restricted }
    private var canInbox: Bool { env.session.can(.accessUnibox) }
    private var canCampaigns: Bool { env.session.can(.viewCampaigns) }
    private var canContacts: Bool { !restricted && env.session.can(.viewContacts) }
    private var canAssistant: Bool { !restricted && env.session.can(.useAI) }
    private var canMailboxes: Bool { !restricted && env.session.can(.manageEmails) }
    private var canAnalytics: Bool { env.session.can(.viewAnalytics) }
    private var canActivity: Bool { !restricted && env.session.can(.viewAnalytics) }
    private var canTemplates: Bool { !restricted && env.session.can(.viewCampaigns) }
    private var canWorkspace: Bool { !restricted }

    /// Whether `tab` exists for this member on this device.
    private func allows(_ tab: AppTab) -> Bool {
        switch tab {
        case .home: canWorkspace
        case .inbox: canInbox
        case .campaigns: canCampaigns
        case .contacts: canContacts
        case .more: true
        case .deals, .tasks, .meetings: canContacts && ShellLayout.isPad
        case .team, .tools: canWorkspace && ShellLayout.isPad
        case .mailboxes: canMailboxes && ShellLayout.isPad
        // Analytics is a phone tab only for restricted members, who have no Home to reach it from.
        case .analytics: canAnalytics && (ShellLayout.isPad || restricted)
        case .templates: canTemplates && ShellLayout.isPad
        case .activity: canActivity && ShellLayout.isPad
        case .assistant: canAssistant && ShellLayout.isPad
        }
    }

    /// Home, or for a restricted member the first surface their roles can read (`restrictedHome` on the web).
    private var landingTab: AppTab {
        guard restricted else { return .home }
        return [AppTab.campaigns, .inbox, .analytics].first { allows($0) } ?? .more
    }

    /// Changes whenever the shell's gates could: a switch, a role or a scope change.
    private var accessKey: String {
        "\(env.session.currentOrgID ?? "")|\(env.session.effectivePermissions.rawValue)|\(restricted)"
    }

    /// Moves off a tab this member or device cannot show; a sidebar page on iPhone opens More.
    private func sanitizeSelection() {
        guard !allows(selection) else { return }
        selection = selection.isSidebarOnly && !restricted ? .more : landingTab
    }

    /// The round button: the current screen's own action, else Remie.
    private var barAction: TabBarAction? {
        if let action = tabBar.screenAction { return action }
        guard canAssistant else { return nil }
        return TabBarAction(title: "Ask Remie", symbol: "sparkle", mark: true) { openAssistant() }
    }

    /// What search may open: the tabs this shell shows, and Remie where allowed.
    private func commandShell(sidebar: Bool) -> CommandShell {
        let assistant: @MainActor () -> Void = { openAssistant(inSidebar: sidebar) }
        return CommandShell(
            allows: { tab in allows(tab) },
            select: { tab in if allows(tab) { selection = tab } },
            openAssistant: canAssistant ? assistant : nil,
            openSearch: { openSearch() }
        )
    }

    /// Opens search once; never over Remie or the tour, and never a second copy.
    private func openSearch() {
        guard !showSearch, !showAssistant, !env.session.productTourOpen, env.session.phase == .ready else { return }
        showSearch = true
    }

    private func openAssistant(inSidebar: Bool = false) {
        guard canAssistant else { return }
        assistantResource = env.realtime.focusedResource
        if inSidebar { selection = .assistant } else { showAssistant = true }
    }

    /// Scripted debug runs open Remie on launch, optionally with a first prompt.
    private var debugPrompt: String? {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["WARMBLY_DEBUG_ASSISTANT"], !raw.isEmpty {
            return raw == "1" ? "" : raw
        }
        #endif
        return nil
    }

    /// Scripted debug runs open a chosen screen; the first-run tour stays out of their way.
    private var isScriptedRun: Bool {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        return env["WARMBLY_DEBUG_TAB"] != nil || env["WARMBLY_DEBUG_ASSISTANT"] != nil
        #else
        return false
        #endif
    }

    private var items: [WTabItem] {
        var items: [WTabItem] = []
        if canWorkspace {
            items.append(WTabItem(tab: .home, title: "Home", symbol: "house"))
        }
        if canInbox {
            items.append(WTabItem(tab: .inbox, title: "Inbox", symbol: "tray", badge: env.badges.uniboxUnread))
        }
        if canCampaigns {
            items.append(WTabItem(tab: .campaigns, title: "Campaigns", symbol: "paperplane"))
        }
        if canContacts {
            items.append(WTabItem(tab: .contacts, title: "Contacts", symbol: "person.2"))
        }
        if restricted, canAnalytics {
            items.append(WTabItem(tab: .analytics, title: "Analytics", symbol: "chart.bar"))
        }
        items.append(WTabItem(tab: .more, title: "More", symbol: "square.grid.2x2"))
        return items
    }

    /// Settings and Remie sit at the sidebar's foot, so they are not rows here.
    private var sidebarSections: [AppSidebarSection] {
        var main: [AppSidebarItem] = []
        if canWorkspace {
            main.append(AppSidebarItem(tab: .home, title: "Home", symbol: "house"))
        }
        if canInbox {
            main.append(AppSidebarItem(tab: .inbox, title: "Inbox", symbol: "tray", badge: env.badges.uniboxUnread))
        }
        if canCampaigns {
            main.append(AppSidebarItem(tab: .campaigns, title: "Campaigns", symbol: "paperplane"))
        }
        if canContacts {
            main.append(AppSidebarItem(tab: .contacts, title: "Contacts", symbol: "person.2"))
        }
        var sections = [AppSidebarSection(id: "main", items: main)]
        if canContacts {
            sections.append(AppSidebarSection(id: "sales", title: "Sales", items: [
                AppSidebarItem(tab: .deals, title: "Deals", symbol: "briefcase"),
                AppSidebarItem(tab: .tasks, title: "Tasks", symbol: "checklist"),
                AppSidebarItem(tab: .meetings, title: "Meetings", symbol: "calendar"),
            ]))
        }
        var workspace: [AppSidebarItem] = []
        if canWorkspace {
            workspace.append(AppSidebarItem(tab: .tools, title: "Workspace tools", symbol: "square.grid.2x2"))
        }
        if canMailboxes {
            workspace.append(AppSidebarItem(tab: .mailboxes, title: "Mailboxes", symbol: "envelope"))
        }
        if canAnalytics {
            workspace.append(AppSidebarItem(tab: .analytics, title: "Analytics", symbol: "chart.bar"))
        }
        if canTemplates {
            workspace.append(AppSidebarItem(tab: .templates, title: "Templates", symbol: "doc.on.doc"))
        }
        if canWorkspace {
            workspace.append(AppSidebarItem(tab: .team, title: "Teams and roles", symbol: "person.3"))
        }
        if canActivity {
            workspace.append(AppSidebarItem(tab: .activity, title: "Activity", symbol: "clock.arrow.circlepath"))
        }
        if !workspace.isEmpty {
            sections.append(AppSidebarSection(id: "workspace", title: "Workspace", items: workspace))
        }
        return sections
    }

    var body: some View {
        GeometryReader { geo in
            let shell = ShellLayout.resolve(geo.size, safeArea: geo.safeAreaInsets, systemBarEdge: systemBarEdge, sidebarHidden: sidebarHidden)
            HStack(spacing: 0) {
                if shell.bar == .sidebar {
                    AppSidebar(
                        selection: Binding(get: { selection }, set: { tab in
                            if tab == .assistant { openAssistant(inSidebar: true) } else { selection = tab }
                        }),
                        sections: sidebarSections,
                        showsAssistant: canAssistant,
                        topInset: geo.safeAreaInsets.top,
                        onCollapse: { setSidebarHidden(true) }
                    )
                    .frame(width: ShellLayout.sidebarWidth)
                    .ignoresSafeArea(edges: .vertical)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                    Rectangle()
                        .fill(WTheme.hairline)
                        .frame(width: 1)
                        .ignoresSafeArea(edges: .vertical)
                }
                tabs
                    // Teammates' pointers on this page; it takes touches only in its explicit pointer mode.
                    .overlay { LivePageLayer() }
                    // Above the tab content only, so the sidebar and strips keep their own layout.
                    .safeAreaInset(edge: .top, spacing: 0) {
                        VStack(spacing: 0) {
                            // A client view says so above everything it narrows, with its way out.
                            ClientPreviewBar()
                            WorkspaceStatusBanner(store: workspaceStatus)
                        }
                    }
            }
            .padding(stripShortfall(shell, safeArea: geo.safeAreaInsets))
            .overlay { strip(shell, safeArea: geo.safeAreaInsets) }
            .background { TabShortcuts(items: items, selection: $selection) }
            .background { shortcuts(sidebar: shell.bar == .sidebar) }
            .background(WTheme.canvas.ignoresSafeArea())
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if shell.bar == .bottom, !tabBar.isHidden {
                    WTabBar(
                        items: items,
                        selection: $selection,
                        action: barAction,
                        onShowSidebar: canShowSidebar(geo.size) ? { setSidebarHidden(false) } : nil
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.86), value: shell.bar)
            .environment(\.commandShell, commandShell(sidebar: shell.bar == .sidebar))
            .sheet(isPresented: $showSearch) {
                CommandSearchSheet()
                    .environment(\.commandShell, commandShell(sidebar: shell.bar == .sidebar))
                    .environment(\.shellLayout, shell)
            }
            .environment(\.shellLayout, shell)
            .environment(\.surfaceStyle, ShellLayout.isPad ? .canvas : .grouped)
        }
        .background(VerticalBarEdgeReader(edge: $systemBarEdge))
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: tabBar.isHidden)
        .environment(tabBar)
        .environment(workspaceStatus)
        .fullScreenCover(isPresented: $showAssistant, onDismiss: { assistantResource = nil }) {
            AssistantView(page: selection.rawValue, initialPrompt: debugPrompt.flatMap { $0.isEmpty ? nil : $0 },
                          resource: assistantResource)
        }
        .sheet(isPresented: Binding(
            get: { env.session.productTourOpen && !showAssistant && !showSearch && env.session.invitationNotice == nil },
            set: { open in if !open { Task { await env.session.finishProductTour() } } }
        )) {
            ProductTourView()
                .presentationDetents([.large])
        }
        .onAppear {
            // The sidebar pages are not tabs on iPhone, and a restricted member has no Home.
            sanitizeSelection()
            if debugPrompt != nil, canAssistant { showAssistant = true }
            if env.session.productTourDue, !isScriptedRun { env.session.productTourOpen = true }
        }
        .onChange(of: accessKey) { _, _ in
            // A switch or a role change can take the open tab away; Remie closes with it.
            if !canAssistant { showAssistant = false; assistantResource = nil }
            // Search re-reads every gate as it draws, so it stays open; a lost member closes with the shell.
            if restricted { env.session.productTourOpen = false }
            sanitizeSelection()
        }
        .uniboxBadgeLifecycle()
        // Presence and live collaboration follow this member, workspace, role and tab.
        .collaborationShell(tab: selection)
        // Links, pushes and notification rows open here, in this member and workspace.
        .appRoutingShell { tab in
            if allows(tab) { selection = tab }
        }
        .environment(\.switchTab) { tab in
            if allows(tab) {
                selection = tab
            } else if tab.isSidebarOnly, !restricted {
                selection = .more
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            tabBar.setKeyboard(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            tabBar.setKeyboard(false)
        }
    }

    /// A hidden sidebar comes back from the bar, in an iPad window wide enough to hold it.
    private func canShowSidebar(_ size: CGSize) -> Bool {
        sidebarHidden && ShellLayout.isPad && size.width >= ShellLayout.sidebarMinWindowWidth
    }

    private func setSidebarHidden(_ hidden: Bool) {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { sidebarHidden = hidden }
    }

    /// Command-K searches, Command-J asks Remie, Control-Command-S toggles the sidebar.
    private func shortcuts(sidebar: Bool) -> some View {
        Group {
            Button("Search") { openSearch() }
                .keyboardShortcut("k", modifiers: .command)
            if canAssistant {
                Button("Ask Remie") {
                    openAssistant(inSidebar: sidebar)
                }
                .keyboardShortcut("j", modifiers: .command)
            }
            if ShellLayout.isPad {
                Button(sidebarHidden ? "Show Sidebar" : "Hide Sidebar") { setSidebarHidden(!sidebarHidden) }
                    .keyboardShortcut("s", modifiers: [.control, .command])
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    /// The tab bar in the system's side strip, under the status bar, where a
    /// system tab bar sits on iPhone Duo. On the cover screen it steps aside
    /// like the bottom bar; unfolded, a screen's request is for the phone
    /// layout, so only the keyboard hides it.
    @ViewBuilder
    private func strip(_ shell: ShellLayout, safeArea: EdgeInsets) -> some View {
        let hidden = tabBar.keyboardVisible || (tabBar.isHidden && shell.windowSize.width < ShellLayout.railMinWindowWidth)
        if case .strip(let edge) = shell.bar, !hidden {
            let inset = edge == .leading ? safeArea.leading : safeArea.trailing
            WTabRail(items: items, selection: $selection, action: barAction)
                .frame(width: max(inset, ShellLayout.railWidth))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge == .leading ? .bottomLeading : .bottomTrailing)
                .ignoresSafeArea(.container, edges: .horizontal)
                .ignoresSafeArea(.keyboard)
                .transition(.move(edge: edge == .leading ? .leading : .trailing).combined(with: .opacity))
        }
    }

    /// Room the content gives up when the system's strip is narrower than the rail.
    private func stripShortfall(_ shell: ShellLayout, safeArea: EdgeInsets) -> EdgeInsets {
        guard case .strip(let edge) = shell.bar else { return EdgeInsets() }
        let inset = edge == .leading ? safeArea.leading : safeArea.trailing
        let shortfall = max(ShellLayout.railWidth - inset, 0)
        return edge == .leading ? EdgeInsets(top: 0, leading: shortfall, bottom: 0, trailing: 0)
            : EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: shortfall)
    }

    private var tabs: some View {
        TabView(selection: $selection) {
            if canWorkspace {
                Tab("Home", systemImage: "house", value: AppTab.home) {
                    HomeView().toolbarVisibility(.hidden, for: .tabBar)
                }
            }
            if canInbox {
                Tab("Inbox", systemImage: "tray", value: AppTab.inbox) {
                    UniboxRootView().toolbarVisibility(.hidden, for: .tabBar)
                }
            }
            if canCampaigns {
                Tab("Campaigns", systemImage: "paperplane", value: AppTab.campaigns) {
                    CampaignsRootView().toolbarVisibility(.hidden, for: .tabBar)
                }
            }
            if canContacts {
                Tab("Contacts", systemImage: "person.2", value: AppTab.contacts) {
                    ContactsRootView().toolbarVisibility(.hidden, for: .tabBar)
                }
            }
            Tab("More", systemImage: "square.grid.2x2", value: AppTab.more) {
                MoreRootView().toolbarVisibility(.hidden, for: .tabBar)
            }
            if ShellLayout.isPad {
                sidebarPages
            } else if restricted, canAnalytics {
                Tab("Analytics", systemImage: "chart.bar", value: AppTab.analytics) {
                    AnalyticsRootView().sidebarDestination()
                }
            }
        }
        // Keeps the system's own iPad tab strip from appearing above our chrome.
        .tabViewStyle(.tabBarOnly)
    }

    /// The pages the settings hub opens on iPhone, each a destination of its
    /// own in the iPad sidebar.
    @TabContentBuilder<AppTab>
    private var sidebarPages: some TabContent<AppTab> {
        if canContacts {
            Tab("Deals", systemImage: "briefcase", value: AppTab.deals) { CRMDealsView().sidebarDestination() }
            Tab("Tasks", systemImage: "checklist", value: AppTab.tasks) { CRMTasksView().sidebarDestination() }
            Tab("Meetings", systemImage: "calendar", value: AppTab.meetings) { CRMMeetingsView().sidebarDestination() }
        }
        if canMailboxes {
            Tab("Mailboxes", systemImage: "envelope", value: AppTab.mailboxes) { MailboxesRootView().sidebarDestination() }
        }
        if canAnalytics {
            Tab("Analytics", systemImage: "chart.bar", value: AppTab.analytics) { AnalyticsRootView().sidebarDestination() }
        }
        if canActivity {
            Tab("Activity", systemImage: "clock.arrow.circlepath", value: AppTab.activity) {
                NavigationStack { AuditLogView() }.sidebarDestination()
            }
        }
        if canTemplates {
            Tab("Templates", systemImage: "doc.on.doc", value: AppTab.templates) {
                NavigationStack { TemplateLibraryView() }.sidebarDestination()
            }
        }
        if canWorkspace {
            Tab("Workspace tools", systemImage: "square.grid.2x2", value: AppTab.tools) {
                WorkspaceToolsView().sidebarDestination()
            }
            Tab("Teams and roles", systemImage: "person.3", value: AppTab.team) {
                NavigationStack { WorkspaceTeamView() }.sidebarDestination()
            }
        }
        if canAssistant {
            Tab("Remie", systemImage: "sparkle", value: AppTab.assistant) {
                AssistantView(page: AppTab.assistant.rawValue, initialPrompt: nil, resource: assistantResource).sidebarDestination()
            }
        }
    }
}

private extension View {
    /// A standalone tab has no presenting cover to dismiss.
    func sidebarDestination() -> some View {
        environment(\.isSidebarDestination, true).toolbarVisibility(.hidden, for: .tabBar)
    }
}

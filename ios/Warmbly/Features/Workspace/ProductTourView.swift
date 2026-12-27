import SwiftUI

/// The tour follows the current member's permissions.
struct ProductTourView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.switchTab) private var switchTab
    @State private var index = 0
    @State private var finishing = false

    private struct Page: Identifiable {
        let id: String
        let symbol: String
        let title: String
        let body: String
        var tab: AppTab?
    }

    private var pages: [Page] {
        let session = env.session
        var pages = [Page(id: "welcome", symbol: "hand.wave", title: "Welcome to Warmbly",
                          body: "Swipe through the tools you can use in this workspace. You can replay the tour from Workspace tools.")]
        if session.can(.manageEmails) {
            pages.append(Page(id: "mailboxes", symbol: "envelope.badge", title: "Mailboxes and warmup",
                              body: "Connect the mailboxes you send from. Choose a warmup schedule and follow each mailbox's sending activity.",
                              tab: ShellLayout.isPad ? .mailboxes : .more))
        }
        if session.can(.viewContacts) {
            pages.append(Page(id: "contacts", symbol: "person.2", title: "Contacts and CRM",
                              body: "Import or find leads, group them with labels and segments, and track deals, tasks and meetings.",
                              tab: .contacts))
        }
        if session.can(.viewCampaigns) {
            pages.append(Page(id: "campaigns", symbol: "paperplane", title: "Campaigns",
                              body: "Open a campaign to review the sequence, check its schedule and see how many people replied.",
                              tab: .campaigns))
        }
        if session.can(.accessUnibox) {
            pages.append(Page(id: "inbox", symbol: "tray", title: "One inbox for every reply",
                              body: "Read conversations from your mailboxes in one place. Filter by mailbox, label or read status.",
                              tab: .inbox))
        }
        if session.can(.useAI) {
            pages.append(Page(id: "remie", symbol: "sparkle", title: "Ask Remie",
                              body: "Remie, the assistant, can draft copy, answer questions about your workspace and help you set things up."))
        }
        pages.append(Page(id: "done", symbol: "checkmark.circle", title: "You're set",
                          body: "Open Workspace tools to find a page by name or browse the tools available to you."))
        return pages
    }

    var body: some View {
        let pages = pages
        let last = index >= pages.count - 1
        NavigationStack {
            TabView(selection: $index) {
                ForEach(Array(pages.enumerated()), id: \.element.id) { offset, page in
                    VStack(spacing: 18) {
                        Spacer(minLength: 0)
                        Image(systemName: page.symbol)
                            .font(.system(size: 52, weight: .regular))
                            .foregroundStyle(WTheme.accent)
                            .frame(width: 104, height: 104)
                            .background(WTheme.accent.opacity(0.1), in: Circle())
                            .accessibilityHidden(true)
                        Text(page.title)
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(WTheme.ink)
                            .multilineTextAlignment(.center)
                        Text(page.body)
                            .font(.body)
                            .foregroundStyle(WTheme.inkSecondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        if let tab = page.tab {
                            Button("Show me") { open(tab) }
                                .buttonStyle(.bordered)
                                .controlSize(.large)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 28)
                    .frame(maxWidth: 520)
                    .accessibilityElement(children: .contain)
                    .tag(offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            .safeAreaInset(edge: .bottom) {
                Button {
                    if last { finish() } else { withAnimation { index += 1 } }
                } label: {
                    Text(last ? "Get started" : "Next")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
                .disabled(finishing)
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
                .frame(maxWidth: 520)
            }
            .toolbar {
                if !last {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Skip") { finish() }.disabled(finishing)
                    }
                }
            }
            .background(WTheme.canvas.ignoresSafeArea())
        }
        .interactiveDismissDisabled()
        .onChange(of: pages.count) { if index >= pages.count { index = max(pages.count - 1, 0) } }
    }

    private func open(_ tab: AppTab) {
        switchTab(tab)
        finish()
    }

    private func finish() {
        guard !finishing else { return }
        finishing = true
        Task { await env.session.finishProductTour() }
    }
}

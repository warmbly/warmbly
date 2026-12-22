import SwiftUI

/// All pending scheduled sends across the org, with cancel. Reloads on the
/// unibox pulse (the web polls this; we lean on the realtime spine + refresh).
struct UniboxScheduledView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var store = UniboxScheduledStore()
    @State private var cancelTarget: ScheduledSend?
    @State private var cancelError: String?

    private var canCancel: Bool { env.session.canAct(.accessUnibox) }

    var body: some View {
        content
            .navigationTitle("Scheduled")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(WTheme.canvas, for: .navigationBar)
            .background(WTheme.canvas)
            .task { await store.load(env.api) }
            .onChange(of: env.realtime.pulse(for: .unibox)) {
                Task { await store.load(env.api) }
            }
            .confirmationDialog(
                "Cancel scheduled send?",
                isPresented: Binding(
                    get: { cancelTarget != nil },
                    set: { if !$0 { cancelTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: cancelTarget
            ) { item in
                Button("Cancel send", role: .destructive) {
                    Task { await cancel(item) }
                }
            } message: { _ in
                Text("This send won't go out.")
            }
            .alert("Couldn't cancel", isPresented: Binding(
                get: { cancelError != nil },
                set: { if !$0 { cancelError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(cancelError ?? "")
            }
    }

    @ViewBuilder
    private var content: some View {
        if store.isLoading, !store.hasLoaded {
            ScrollView { SkeletonRows(rows: 6) }
        } else if let error = store.errorMessage, store.items.isEmpty {
            ErrorStateView(title: "Couldn't load scheduled sends", message: error) {
                await store.load(env.api)
            }
        } else if store.items.isEmpty {
            EmptyStateView(
                title: "Nothing scheduled",
                message: "Scheduled replies show up here until they send."
            )
        } else {
            List {
                ForEach(store.items) { item in
                    scheduledRow(item)
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                    .listRowBackground(WTheme.canvas)
                    .listRowSeparatorTint(WTheme.hairline)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if canCancel {
                            Button(role: .destructive) {
                                cancelTarget = item
                            } label: {
                                Label("Cancel", systemImage: "xmark.circle")
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable { await store.load(env.api) }
        }
    }

    /// A send in a conversation opens that conversation; a new message has none to open.
    @ViewBuilder
    private func scheduledRow(_ item: ScheduledSend) -> some View {
        let row = ScheduledRow(item: item, showThread: true, canCancel: canCancel) { cancelTarget = item }
        if let thread = item.threadID, !thread.isEmpty {
            NavigationLink {
                UniboxThreadView(threadID: thread, subject: item.subject, mailboxID: item.accountID)
            } label: {
                row
            }
        } else {
            row
        }
    }

    private func cancel(_ item: ScheduledSend) async {
        do {
            try await store.cancel(env.api, taskID: item.taskID)
        } catch {
            cancelError = error.localizedDescription
        }
    }
}

// MARK: - Shared scheduled row

/// One pending scheduled send. `onCancel` is invoked by the trailing button;
/// list callers additionally wire `.swipeActions`.
struct ScheduledRow: View {
    let item: ScheduledSend
    var showThread: Bool = true
    /// Hides the cancel control for a member who reads the inbox but does not act in it.
    var canCancel = true
    var onCancel: () -> Void

    private var recipients: String {
        (item.to ?? []).map(UniboxAddress.display).joined(separator: ", ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: "clock", tone: .amber, size: 38)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.subject?.isEmpty == false ? (item.subject ?? "") : "(no subject)")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                if !recipients.isEmpty {
                    Text("to \(recipients)")
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
                if let snippet = item.snippet, !snippet.isEmpty {
                    Text(snippet)
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkTertiary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    LiveDot(color: WTheme.warning, size: 5, pulsing: false)
                    Text(UniboxFormat.absoluteTime(item.scheduledAt))
                        .foregroundStyle(WTheme.ink)
                        .monospacedDigit()
                    if let account = item.accountEmail, !account.isEmpty {
                        Text("· \(account)")
                            .foregroundStyle(WTheme.inkTertiary)
                            .lineLimit(1)
                    }
                }
                .font(.system(size: 12.5, weight: .medium))
                .padding(.top, 4)
            }
            Spacer(minLength: 6)
            if canCancel {
                Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(WTheme.inkSecondary)
                    .frame(width: 30, height: 30)
                    .background(WTheme.raised, in: Circle())
                    .overlay(Circle().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
            }
            .buttonStyle(.plain)
                .accessibilityLabel("Cancel scheduled send")
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

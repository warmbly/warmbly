import SwiftUI

// The four contact-detail sections. Each: SkeletonRows on first load, stale
// data during reloads, ErrorStateView on failure, EmptyStateView when empty,
// .refreshable, and reload on the relevant realtime pulse.

// MARK: - Emails

struct ContactEmailsSection: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(WorkspaceStatusStore.self) private var status: WorkspaceStatusStore?
    let store: ContactDetailStore

    /// The send whose copy is open; held only while its sheet is.
    @State private var opened: ContactEmailActivity?

    private var feed: ContactFeed<ContactEmailActivity> { store.emails }
    private var copyGate: ContactAccess.SentCopyGate { ContactAccess.sentCopyGate(env.session, status) }
    private var canOpenCopy: Bool { copyGate == .open && store.unavailable == nil }

    var body: some View {
        Group {
            if !ContactAccess.canView(env.session) {
                ContactSectionLocked()
            } else if let gone = store.unavailable {
                ContactSectionGone(message: gone)
            } else if feed.loading, !feed.loaded {
                ScrollView { SkeletonRows(rows: 6) }
            } else if feed.unavailable {
                ContactSectionUnavailable(message: feed.error) { await store.loadEmails(env) }
            } else if let error = feed.error, feed.rows.isEmpty {
                ErrorStateView(title: "Couldn't load emails", message: error) {
                    await store.loadEmails(env)
                }
            } else if feed.rows.isEmpty {
                EmptyStateView(title: "No emails", message: "Sent emails to this contact will show here.")
            } else {
                List {
                    if let error = feed.error {
                        ContactRefreshBanner(message: error) { await store.loadEmails(env) }
                    }
                    if copyGate == .plan, let note = copyGate.refusal {
                        Label(note, systemImage: "tray.slash")
                            .font(.footnote)
                            .foregroundStyle(WTheme.inkTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .contactRowChrome()
                    }
                    ForEach(feed.rows) { email in
                        row(email)
                            .contactRowChrome()
                    }
                    if feed.hasMore {
                        loadMoreRow(error: feed.moreError) { await store.loadEmails(env, more: true) }
                    }
                }
                .contactListChrome()
                .refreshable { await store.loadEmails(env) }
            }
        }
        .task { if !store.emails.loaded { await store.loadEmails(env) } }
        .onChange(of: env.realtime.pulse(for: .campaigns)) {
            Task { await store.loadEmails(env) }
        }
        .onChange(of: canOpenCopy) { _, allowed in
            if !allowed { opened = nil }
        }
        .onChange(of: ContactAccess.sentCopyScope(env.session)) { opened = nil }
        .sheet(item: $opened) { email in
            ContactSentEmailSheet(contactID: store.contactID, email: email)
        }
    }

    /// Opening the copy is a deliberate tap; members without inbox access see the row only.
    @ViewBuilder
    private func row(_ email: ContactEmailActivity) -> some View {
        if canOpenCopy {
            Button {
                opened = email
            } label: {
                HStack(spacing: 8) {
                    ContactEmailRow(email: email)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(WTheme.inkTertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the email as it was sent")
        } else {
            ContactEmailRow(email: email)
        }
    }
}

struct ContactEmailRow: View {
    let email: ContactEmailActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(email.subject?.isEmpty == false ? email.subject! : "(no subject)")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let sent = email.sentAt {
                    Text(WFormat.relative(sent))
                        .font(WFont.meta(11))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkTertiary)
                }
            }
            HStack(spacing: 6) {
                if let account = email.emailAccountEmail, !account.isEmpty {
                    Text(account)
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
                if let campaign = email.campaignName, !campaign.isEmpty {
                    Text("·").foregroundStyle(WTheme.inkTertiary).font(.system(size: 13.5))
                    Text(campaign)
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
            }
            engagementChips
                .padding(.top, 2)
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var engagementChips: some View {
        HStack(spacing: 6) {
            if email.bouncedAt != nil {
                miniChip("Bounced", tone: .rose)
            }
            if email.repliedAt != nil {
                miniChip("Replied", tone: .emerald)
            }
            if email.clickedAt != nil {
                miniChip("Clicked", tone: .sky)
            }
            if email.openedAt != nil {
                miniChip("Opened", tone: .sky)
            }
            if email.openedAt == nil, email.clickedAt == nil, email.repliedAt == nil, email.bouncedAt == nil {
                miniChip("Sent", tone: .slate)
            }
            Spacer(minLength: 0)
        }
    }

    private func miniChip(_ text: String, tone: Tone) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tone.color)
                .frame(width: 5, height: 5)
            Text(text)
                .font(WFont.meta(10, weight: .medium))
                .foregroundStyle(WTheme.inkSecondary)
        }
        .padding(.horizontal, 7)
        .frame(height: 20)
        .background(WTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }
}

// MARK: - Timeline

struct ContactTimelineSection: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(WorkspaceStatusStore.self) private var status: WorkspaceStatusStore?
    let store: ContactDetailStore

    /// The send whose copy is open; held only while its sheet is.
    @State private var sentCopy: ContactEmailActivity?

    private var feed: ContactFeed<ContactTimelineEntry> { store.timeline }
    private var copyGate: ContactAccess.SentCopyGate { ContactAccess.sentCopyGate(env.session, status) }
    private var canOpenCopy: Bool { copyGate == .open && store.unavailable == nil }

    private var filter: Binding<ContactTimelineFilter> {
        Binding(get: { store.timelineFilter }, set: { store.setTimelineFilter($0) })
    }

    /// Changes whenever the read ahead should look again; its own request is never cancelled by it.
    private struct LookKey: Hashable {
        var filter: ContactTimelineFilter
        var rows: Int
        var matches: Int
        var busy: Bool
        var blocked: Bool
    }

    var body: some View {
        let visible = store.timelineFilter.apply(feed.rows)
        Group {
            if !ContactAccess.canView(env.session) {
                ContactSectionLocked()
            } else if let gone = store.unavailable {
                ContactSectionGone(message: gone)
            } else if feed.loading, !feed.loaded {
                ScrollView { SkeletonRows(rows: 6) }
            } else if feed.unavailable {
                ContactSectionUnavailable(message: feed.error) { await store.loadTimeline(env) }
            } else if let error = feed.error, feed.rows.isEmpty {
                ErrorStateView(title: "Couldn't load timeline", message: error) {
                    await store.loadTimeline(env)
                }
            } else if feed.rows.isEmpty, !feed.hasMore, !store.timelineFilter.isActive {
                EmptyStateView(title: "No activity", message: "This contact's activity will appear here over time.")
            } else {
                list(visible)
            }
        }
        .task { if !store.timeline.loaded { await store.loadTimeline(env) } }
        .task(id: LookKey(
            filter: store.timelineFilter,
            rows: feed.rows.count,
            matches: visible.count,
            busy: feed.loading || feed.loadingMore,
            blocked: store.timelineLookStopped || feed.moreError != nil || feed.error != nil
        )) {
            guard store.shouldLookFurther(matches: visible.count) else { return }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, store.shouldLookFurther(matches: store.timelineFilter.apply(store.timeline.rows).count) else { return }
            // Unstructured so the key change its own loading causes does not cancel the page mid-read.
            Task { await store.lookFurther(env) }
        }
        .onChange(of: env.realtime.pulse(for: .contacts)) {
            Task { await store.loadTimeline(env) }
        }
        .onChange(of: canOpenCopy) { _, allowed in
            if !allowed { sentCopy = nil }
        }
        .onChange(of: ContactAccess.sentCopyScope(env.session)) { sentCopy = nil }
        .sheet(item: $sentCopy) { email in
            ContactSentEmailSheet(contactID: store.contactID, email: email)
        }
    }

    private func list(_ visible: [ContactTimelineEntry]) -> some View {
        let active = store.timelineFilter.isActive
        let items = ContactTimelineItem.build(visible)
        return List {
            ContactTimelineFilterBar(filter: filter, shown: visible.count, loaded: feed.rows.count, hasMore: feed.hasMore)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(WTheme.canvas)
            if let error = feed.error {
                ContactRefreshBanner(message: error) { await store.loadTimeline(env) }
            }
            if items.isEmpty {
                noMatches(active: active)
            }
            ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                ContactTimelineRow(
                    item: item,
                    isFirst: offset == 0,
                    isLast: offset == items.count - 1 && !feed.hasMore,
                    openSentCopy: canOpenCopy ? { sentCopy = $0 } : nil,
                    sentCopyRefusal: copyGate.refusal
                )
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(WTheme.canvas)
            }
            if feed.hasMore {
                if active {
                    filteredFooter(matches: visible.count)
                } else {
                    loadMoreRow(error: feed.moreError) { await store.loadTimeline(env, more: true) }
                }
            } else if active, !feed.rows.isEmpty {
                footnote("Searched all \(feed.rows.count) events in this contact's history.")
            }
        }
        .contactListChrome()
        .refreshable { await store.loadTimeline(env) }
    }

    @ViewBuilder
    private func noMatches(active: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: active ? "line.3.horizontal.decrease.circle" : "clock")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(WTheme.inkTertiary)
                .accessibilityHidden(true)
            Text(active ? (feed.hasMore ? "No matches in the loaded events" : "No events match these filters") : "No activity loaded yet")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .multilineTextAlignment(.center)
            if active {
                Button("Clear filters") {
                    withAnimation(.snappy) { store.setTimelineFilter(ContactTimelineFilter()) }
                }
                .buttonStyle(.bordered)
                .font(.subheadline.weight(.medium))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .listRowSeparator(.hidden)
        .listRowBackground(WTheme.canvas)
        .accessibilityElement(children: .contain)
    }

    /// With a filter on, older pages load only by the bounded read ahead or an explicit tap, never on appear.
    @ViewBuilder
    private func filteredFooter(matches: Int) -> some View {
        if let error = feed.moreError {
            loadMoreRow(error: error) { await store.loadTimeline(env, more: true) }
        } else if feed.loadingMore {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(store.isLookingFurther(matches: matches) ? "Looking further back" : "Loading more")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                Spacer(minLength: 8)
                if store.isLookingFurther(matches: matches) {
                    Button("Stop") { store.stopLookingFurther() }
                        .font(.footnote.weight(.medium))
                        .buttonStyle(.borderless)
                }
            }
            .padding(.vertical, 8)
            .listRowSeparator(.hidden)
            .listRowBackground(WTheme.canvas)
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Matches come from the \(feed.rows.count) most recent events. Older history isn't searched yet.")
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    Task { await store.loadTimeline(env, more: true) }
                } label: {
                    Label("Load more", systemImage: "arrow.down.circle")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .disabled(feed.loading)
            }
            .padding(.vertical, 8)
            .listRowSeparator(.hidden)
            .listRowBackground(WTheme.canvas)
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(WTheme.inkTertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 10)
            .listRowSeparator(.hidden)
            .listRowBackground(WTheme.canvas)
    }
}

/// One activity rail entry; tapping opens what the server recorded about it.
struct ContactTimelineRow: View {
    let item: ContactTimelineItem
    var isFirst = false
    var isLast = false
    /// Opens the read-only sent copy; nil when this member may not read it.
    var openSentCopy: ((ContactEmailActivity) -> Void)?
    /// Why the copy can't open, shown in place of the button.
    var sentCopyRefusal: String?
    @State private var expanded = false

    private var lead: ContactTimelineEntry {
        switch item {
        case let .event(entry, _): entry
        case let .visit(_, hits, _): hits[0]
        }
    }

    private var icon: (name: String, tone: Tone) {
        if case .visit = item { return ("globe", .sky) }
        return ContactTimelineWords.icon(lead)
    }

    private var title: String {
        switch item {
        case .event(let entry, _): return ContactTimelineWords.title(entry)
        case .visit(_, let hits, _): return hits.count == 1 ? ContactTimelineWords.title(hits[0]) : "Website visit · \(hits.count) pages"
        }
    }

    private var detail: String? {
        switch item {
        case .event(let entry, _): return ContactTimelineWords.summary(entry)
        case .visit(_, let hits, _):
            // The feed runs newest first, so the last hit is where the visit started.
            let first = hits.last?.pageHit
            let page = first.flatMap { ContactTimelineWords.nonEmpty($0.title) ?? ContactTimelineWords.nonEmpty($0.path) }
            let from = first.flatMap { ContactTimelineWords.nonEmpty($0.referrerDomain) }.map { "from \($0)" }
            return [page, from].compactMap { $0 }.joined(separator: " · ").nilIfEmpty
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    Rectangle()
                        .fill(isFirst ? Color.clear : WTheme.hairlineStrong)
                        .frame(width: 1, height: 12)
                    Rectangle()
                        .fill(isLast ? Color.clear : WTheme.hairlineStrong)
                        .frame(width: 1)
                        .frame(maxHeight: .infinity)
                }
                Image(systemName: icon.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(icon.tone.color)
                    .frame(width: 28, height: 28)
                    .background(WTheme.raised, in: Circle())
                    .overlay(Circle().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
                    .padding(.top, 10)
            }
            .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Button {
                    withAnimation(.snappy) { expanded.toggle() }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(title)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(WTheme.ink)
                            if lead.machine == true, case .event = item { ContactMachineBadge(reason: lead.machineReason) }
                            Spacer(minLength: 8)
                            if let at = lead.at {
                                Text(WFormat.relative(at))
                                    .font(WFont.meta(11))
                                    .monospacedDigit()
                                    .foregroundStyle(WTheme.inkTertiary)
                            }
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(WTheme.inkTertiary)
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                        }
                        if let detail {
                            Text(detail)
                                .font(.system(size: 13.5))
                                .foregroundStyle(WTheme.inkSecondary)
                                .lineLimit(expanded ? nil : 2)
                                .multilineTextAlignment(.leading)
                        }
                        if let origin = lead.origin, case .event = item {
                            let words = ContactOriginWords.summary(origin, click: lead.type == "email_clicked")
                            if !words.isEmpty {
                                Text(words).font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary).lineLimit(1)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(expanded ? "Hides details" : "Shows details")
                if expanded {
                    switch item {
                    case .event(let entry, _):
                        ContactTimelineDetails(entry: entry, openSentCopy: openSentCopy, sentCopyRefusal: sentCopyRefusal)
                            .padding(.top, 4)
                            .transition(.opacity)
                    case .visit(_, let hits, _):
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(hits.enumerated()), id: \.offset) { _, hit in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(ContactTimelineWords.title(hit) + (ContactTimelineWords.summary(hit).map { " · \($0)" } ?? ""))
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(WTheme.ink)
                                    ContactTimelineDetails(entry: hit, openSentCopy: openSentCopy, sentCopyRefusal: sentCopyRefusal)
                                }
                            }
                        }
                        .padding(.top, 4)
                        .transition(.opacity)
                    }
                }
            }
            .padding(.top, 14)
            .padding(.bottom, 12)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Notes

struct ContactNotesSection: View {
    @Environment(AppEnvironment.self) private var env
    let store: ContactDetailStore

    @State private var draft = ""
    @State private var editing: ContactNote?
    @State private var editText = ""
    @State private var pendingDelete: ContactNote?
    @State private var actionError: String?
    @State private var submitting = false
    @State private var savingEdit = false
    @State private var editError: String?

    private var canManage: Bool { ContactAccess.canManage(env.session) }
    private var feed: ContactFeed<ContactNote> { store.notes }

    var body: some View {
        VStack(spacing: 0) {
            list
            if canManage, ContactAccess.canView(env.session), !feed.unavailable, store.unavailable == nil {
                Hairline()
                composer
            }
        }
        .task { if !store.notes.loaded { await store.loadNotes(env) } }
        .onChange(of: env.realtime.pulse(for: .crm)) {
            Task { await store.loadNotes(env) }
        }
        .onChange(of: canManage) { _, allowed in
            // A role change mid-edit: the sheet closes, the draft text stays for whoever regains it.
            if !allowed { editing = nil; pendingDelete = nil }
        }
        .alert("Delete note?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let note = pendingDelete { Task { await delete(note) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can't be undone.")
        }
        .alert("Couldn't save note", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
        .sheet(item: $editing) { note in
            editSheet(note)
        }
    }

    @ViewBuilder
    private var list: some View {
        if !ContactAccess.canView(env.session) {
            ContactSectionLocked()
        } else if let gone = store.unavailable {
            ContactSectionGone(message: gone)
        } else if feed.loading, !feed.loaded {
            ScrollView { SkeletonRows(rows: 4) }
        } else if feed.unavailable {
            ContactSectionUnavailable(message: feed.error) { await store.loadNotes(env) }
        } else if let error = feed.error, feed.rows.isEmpty {
            ErrorStateView(title: "Couldn't load notes", message: error) {
                await store.loadNotes(env)
            }
        } else if feed.rows.isEmpty {
            EmptyStateView(
                title: "No notes",
                message: canManage ? "Add the first note below." : "Notes your team adds will show here."
            )
        } else {
            List {
                if let error = feed.error {
                    ContactRefreshBanner(message: error) { await store.loadNotes(env) }
                }
                ForEach(feed.rows) { note in
                    ContactNoteRow(note: note)
                        .contactRowChrome()
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if canManage {
                                Button(role: .destructive) {
                                    pendingDelete = note
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                Button {
                                    beginEdit(note)
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                                .tint(WTheme.paused)
                            }
                        }
                        .contextMenu {
                            if canManage {
                                Button("Edit", systemImage: "pencil") { beginEdit(note) }
                                Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = note }
                            }
                        }
                }
                if feed.hasMore {
                    loadMoreRow(error: feed.moreError) { await store.loadNotes(env, more: true) }
                }
            }
            .contactListChrome()
            .refreshable { await store.loadNotes(env) }
        }
    }

    private func beginEdit(_ note: ContactNote) {
        editText = note.content ?? ""
        editError = nil
        editing = note
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Add a note", text: $draft, axis: .vertical)
                .font(.system(size: 15))
                .foregroundStyle(WTheme.ink)
                .lineLimit(1 ... 4)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .crmFieldChrome(radius: 20)
            Button {
                Task { await submit() }
            } label: {
                ZStack {
                    Circle()
                        .fill(canSubmit ? WTheme.ink : WTheme.fill)
                    if submitting {
                        ProgressView()
                            .controlSize(.small)
                            .tint(WTheme.inkInverse)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(canSubmit ? WTheme.inkInverse : WTheme.inkTertiary)
                    }
                }
                .frame(width: 40, height: 40)
                .animation(.snappy, value: canSubmit)
            }
            .buttonStyle(TapScaleStyle())
            .disabled(!canSubmit || submitting)
            .accessibilityLabel("Add note")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(WTheme.canvas)
    }

    private var canSubmit: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func editSheet(_ note: ContactNote) -> some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Note", text: $editText, axis: .vertical)
                    .font(.system(size: 15))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(3 ... 12)
                    .padding(14)
                    .crmFieldChrome(radius: 16)
                if let editError {
                    Label(editError, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(WTheme.negative)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(16)
            .background(WTheme.canvas)
            .navigationTitle("Edit note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { editing = nil }
                        .disabled(savingEdit)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if savingEdit {
                        ProgressView()
                    } else {
                        Button("Save") {
                            Task { await saveEdit(note) }
                        }
                        .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // An unsaved edit is not dropped by a stray swipe.
        .interactiveDismissDisabled(savingEdit || editText != (note.content ?? ""))
    }

    private func submit() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !submitting else { return }
        submitting = true
        defer { submitting = false }
        do {
            try await store.addNote(env, content: text)
            // Only the text that was sent is cleared; anything typed while it saved stays.
            if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func saveEdit(_ note: ContactNote) async {
        let text = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !savingEdit else { return }
        savingEdit = true
        defer { savingEdit = false }
        do {
            try await store.updateNote(env, noteID: note.id, content: text)
            if editing?.id == note.id { editing = nil }
        } catch {
            // Shown in the sheet, which stays open with the member's text.
            editError = error.localizedDescription
        }
    }

    private func delete(_ note: ContactNote) async {
        do {
            try await store.deleteNote(env, noteID: note.id)
        } catch {
            actionError = error.localizedDescription
        }
    }
}

struct ContactNoteRow: View {
    let note: ContactNote

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(note.content ?? "")
                .font(.system(size: 15))
                .foregroundStyle(WTheme.ink)
            if let date = note.updatedAt ?? note.createdAt {
                Text(WFormat.relative(date))
                    .font(WFont.meta(11))
                    .monospacedDigit()
                    .foregroundStyle(WTheme.inkTertiary)
            }
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Deals

// `ContactDealsSection` (deals and tasks together) lives in ContactCRMSection.swift.

struct ContactDealRow: View {
    let deal: ContactDeal
    /// The stage name, once the pipelines are read.
    var stage: String? = nil

    private var tone: Tone {
        switch deal.status {
        case "won": return .emerald
        case "lost": return .rose
        default: return .sky
        }
    }

    private var valueLabel: String? {
        guard let value = deal.value else { return nil }
        return value.formatted(.currency(code: (deal.currency?.isEmpty == false ? deal.currency! : "USD")).precision(.fractionLength(value.truncatingRemainder(dividingBy: 1) == 0 ? 0 : 2)))
    }

    var body: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "briefcase", tone: tone, size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(deal.name?.isEmpty == false ? deal.name! : "Untitled deal")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                if let line = [stage, valueLabel].compactMap({ $0?.isEmpty == false ? $0 : nil }).joined(separator: " · ").nilIfEmpty {
                    Text(line)
                        .font(WFont.meta(12.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.inkSecondary)
                }
            }
            Spacer(minLength: 8)
            StatusPill(text: (deal.status ?? "open").capitalized, tone: tone)
        }
        .padding(.vertical, 7)
    }
}

// MARK: - Shared rows

/// The next page: asked for as the row appears, or by hand once a request for it failed.
@MainActor @ViewBuilder
func loadMoreRow(error: String? = nil, _ action: @escaping @MainActor () async -> Void) -> some View {
    if let error {
        Button {
            Task { @MainActor in await action() }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Label("Couldn't load more", systemImage: "exclamationmark.triangle")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(WTheme.ink)
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Tap to try again")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WTheme.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowBackground(WTheme.canvas)
    } else {
        HStack {
            Spacer()
            ProgressView().controlSize(.small)
            Spacer()
        }
        .listRowSeparator(.hidden)
        .listRowBackground(WTheme.canvas)
        .accessibilityLabel("Loading more")
        .onAppear { Task { @MainActor in await action() } }
    }
}

/// A reload failed while older rows are still on screen: say so and offer to retry.
struct ContactRefreshBanner: View {
    let message: String
    let retry: @MainActor () async -> Void
    @State private var retrying = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "arrow.clockwise.circle")
                .foregroundStyle(WTheme.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Couldn't refresh. Showing what was loaded before.")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(WTheme.ink)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(WTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button {
                Task { @MainActor in
                    retrying = true
                    await retry()
                    retrying = false
                }
            } label: {
                if retrying { ProgressView().controlSize(.small) } else { Text("Retry") }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(retrying)
        }
        .padding(.vertical, 6)
        .listRowBackground(WTheme.canvas)
        .listRowSeparator(.hidden)
    }
}

/// The member's role no longer covers this contact's history.
struct ContactSectionLocked: View {
    var body: some View {
        EmptyStateView(
            title: "No access",
            message: "Viewing a contact's history takes the View contacts permission.",
            symbol: "lock"
        )
    }
}

/// The contact itself was deleted or taken out of reach; its sections are emptied with it.
struct ContactSectionGone: View {
    let message: String

    var body: some View {
        EmptyStateView(title: "Not available", message: message, symbol: "person.crop.circle.badge.xmark")
    }
}

/// The server refused this section for good; nothing it showed earlier is kept.
struct ContactSectionUnavailable: View {
    let message: String?
    let retry: @MainActor () async -> Void

    var body: some View {
        ErrorStateView(
            title: "Not available",
            message: message ?? "This contact is no longer available to you.",
            retry: retry
        )
    }
}

// MARK: - List chrome

extension View {
    /// Plain list on the canvas (no system grouped tint).
    func contactListChrome() -> some View {
        listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(WTheme.canvas)
    }

    /// Canvas row with a hairline separator.
    func contactRowChrome() -> some View {
        listRowBackground(WTheme.canvas)
            .listRowSeparatorTint(WTheme.hairline)
    }
}

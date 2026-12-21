import Combine
import SwiftUI
import UIKit

/// The reply template library on every device; managing campaigns allows create, edit, duplicate, reorder and delete, reading campaigns allows the rest.
struct TemplateLibraryView: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        // A workspace switch starts the library over instead of showing the last one's rows.
        TemplateLibraryContent().id(env.session.currentOrgID ?? "")
    }
}

private enum TemplateSheet: Identifiable {
    case create, edit(EmailTemplate), reorder, copy, images

    var id: String {
        switch self {
        case .create: "create"
        case let .edit(template): "edit-\(template.id)"
        case .reorder: "reorder"
        case .copy: "copy"
        case .images: "images"
        }
    }
}

private struct TemplateLibraryContent: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.shellLayout) private var shell
    @State private var store = TemplatesStore()
    @State private var openTemplate: EmailTemplate?
    @State private var selectedTemplate: EmailTemplate?
    @State private var layout = SplitMetrics.stacked
    @State private var shown = false
    @State private var sheet: TemplateSheet?
    @State private var pendingDelete: EmailTemplate?
    @State private var action = WorkspaceAction()
    @State private var duplicated = 0

    private var canWrite: Bool { env.session.canAct(.manageCampaigns) }
    private var canImages: Bool { !env.session.restricted && env.session.can(.viewCampaigns) }
    private var canCopy: Bool { env.session.memberships.count > 1 }
    private var isSearching: Bool { !store.query.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        GeometryReader { geo in
            let split = SplitMetrics(contentWidth: geo.size.width, shell: shell)
            HStack(spacing: 0) {
                listPane(wide: split.showsDetail)
                    .frame(width: split.showsDetail ? split.listWidth : nil)
                if split.showsDetail {
                    VerticalHairline()
                    DetailColumn(
                        item: selectedTemplate,
                        placeholderTitle: "No template open",
                        placeholderMessage: "Pick a template to preview it, fill in sample values and review its copy.",
                        placeholderSymbol: "text.bubble",
                        onClose: { template in if selectedTemplate == template { selectedTemplate = nil } }
                    ) { template in
                        TemplateDetailView(store: store, template: template)
                    }
                }
            }
            .splitHandoff(showsDetail: split.showsDetail, path: pushed, selection: $selectedTemplate)
            .onAppear { layout = split }
            .onChange(of: split) { _, value in layout = value }
        }
        .background(GroupedSurface.page)
        .navigationDestination(item: $openTemplate) { template in
            TemplateDetailView(store: store, template: template)
        }
        .sheet(item: $sheet) { item in sheetContent(item) }
        .confirmationDialog("Delete this template?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), titleVisibility: .visible, presenting: pendingDelete) { template in
            Button("Delete “\(template.name)”", role: .destructive) { delete(template) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Teammates lose it from the reply composer. Campaign steps that already used it keep their copy.")
        }
        .workspaceAction(action)
        .sensoryFeedback(.success, trigger: duplicated)
        .task(id: store.query) {
            if store.hasLoaded { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled else { return }
            await store.load(env.api)
        }
        .onChange(of: env.realtime.pulse(for: .templates)) {
            Task { await store.load(env.api) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceDidChange)) { _ in
            Task { await store.load(env.api) }
        }
        #if DEBUG
        .onChange(of: store.hasLoaded) {
            if ProcessInfo.processInfo.environment["WARMBLY_DEBUG_TEMPLATE"] != nil, let first = store.templates.first { open(first) }
        }
        #endif
    }

    @ViewBuilder
    private func sheetContent(_ item: TemplateSheet) -> some View {
        switch item {
        case .create:
            TemplateEditorSheet { created in
                store.upsert(created)
                open(created)
            }
        case let .edit(template):
            TemplateEditorSheet(template: template) { updated in
                store.upsert(updated)
                if selectedTemplate?.id == updated.id { selectedTemplate = updated }
            }
        case .reorder:
            NavigationStack { TemplateOrderView(store: store) }
        case .copy:
            NavigationStack { CopyToWorkspaces(subject: .templates(initial: []), presentedInSheet: true) }
        case .images:
            EmailImageLibrarySheet(onInsert: nil)
        }
    }

    private func listPane(wide: Bool) -> some View {
        @Bindable var store = store
        return VStack(spacing: 0) {
            if wide {
                SplitListHeader(title: "Templates", query: $store.query, searchPrompt: "Search templates") { actionsMenu }
            }
            list
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Templates")
        .surfaceTitleDisplayMode()
        .toolbarBackground(GroupedSurface.page, for: .navigationBar)
        .toolbarVisibility(wide ? .hidden : .automatic, for: .navigationBar)
        .toolbar {
            if !wide {
                ToolbarItem(placement: .topBarTrailing) { actionsMenu }
            }
        }
        .searchable(text: $store.query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search templates")
    }

    private var actionsMenu: some View {
        Menu {
            if canWrite {
                Button("New template", systemImage: "plus") { sheet = .create }
                Button("Reorder", systemImage: "arrow.up.arrow.down") { sheet = .reorder }
                    .disabled(store.templates.count < 2 || isSearching)
            }
            if canCopy {
                Button("Copy to workspaces", systemImage: "square.on.square.dashed") { sheet = .copy }
                    .disabled(store.templates.isEmpty)
            }
            if canImages {
                Button("Image library", systemImage: "photo.on.rectangle") { sheet = .images }
            }
        } label: {
            Image(systemName: canWrite ? "plus.circle" : "ellipsis.circle")
                .font(.system(size: 19, weight: .medium))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        } primaryAction: {
            if canWrite { sheet = .create }
        }
        .accessibilityLabel(canWrite ? "New template" : "Template options")
        .accessibilityHint(canWrite ? "Hold for more template options" : "")
    }

    private var pushed: Binding<[EmailTemplate]> {
        Binding(get: { openTemplate.map { [$0] } ?? [] }, set: { openTemplate = $0.first })
    }

    private func open(_ template: EmailTemplate) {
        if layout.showsDetail { selectedTemplate = template } else { openTemplate = template }
    }

    private func isOpen(_ template: EmailTemplate) -> Bool {
        layout.showsDetail && selectedTemplate?.id == template.id
    }

    // MARK: Hero

    private var hero: some View {
        let latest = store.templates.compactMap(\.updatedAt).max()
        return HStack(spacing: 14) {
            SettingsIcon(symbol: "text.bubble.fill", color: Tone.indigo.color, size: 50)
                .symbolEffect(.bounce, value: shown)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    CountUpText(value: shown ? Double(store.templates.count) : 0, format: { "\(Int($0.rounded()))" })
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(WTheme.ink)
                        .animation(.spring(response: 0.9, dampingFraction: 0.9).delay(0.1), value: shown)
                    Text(store.templates.count == 1 ? "reply template" : "reply templates")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(WTheme.inkSecondary)
                }
                Text(latest.map { "Last edited \(WFormat.relative($0))" } ?? "Insert one from any reply in the inbox.")
                    .font(.system(size: 13))
                    .foregroundStyle(WTheme.inkTertiary)
            }
            Spacer(minLength: 0)
        }
        .coverCard()
        .reveal(shown, 0)
    }

    // MARK: List

    @ViewBuilder
    private var list: some View {
        if store.isLoading, !store.hasLoaded {
            ScrollView { AnalyticsLoadingCards().padding(16) }
        } else if let error = store.errorMessage, store.templates.isEmpty {
            ErrorStateView(title: "Couldn't load templates", message: error) {
                await store.load(env.api)
            }
        } else {
            List {
                if !isSearching {
                    Section {
                        hero
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 0, trailing: 0))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }
                if store.templates.isEmpty {
                    Section {
                        emptyState
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                } else {
                    Section {
                        ForEach(store.templates) { template in row(template) }
                    } header: {
                        CoverSectionHeader(title: isSearching ? "Results" : "All templates", count: store.templates.count)
                    }
                    Section {
                        CRMEndMarker(store.templates.count, "template")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(18)
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .contentMargins(.top, 4, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
            .defaultScrollAnchor(SettingsDebug.anchor)
            .refreshable { await store.load(env.api) }
            .onAppear { shown = true }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if isSearching {
            CoverEmptyState(symbol: "magnifyingglass", color: WTheme.inkSecondary, title: "No matching templates", message: "Try a different search.")
        } else if canWrite {
            VStack(spacing: 14) {
                CoverEmptyState(symbol: "text.bubble", color: Tone.indigo.color, title: "No templates yet",
                                message: "Save a reply you send often, then insert it from any conversation or campaign step.")
                Button("New template", systemImage: "plus") { sheet = .create }
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
        } else {
            CoverEmptyState(symbol: "text.bubble", color: Tone.indigo.color, title: "No templates yet",
                            message: "Templates your team saves show up here.")
        }
    }

    // MARK: Row

    private func row(_ template: EmailTemplate) -> some View {
        let tone = TemplateTone.of(template.name)
        return Button {
            open(template)
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Text(String(template.name.prefix(1)).uppercased())
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(tone.color)
                    .frame(width: 40, height: 40)
                    .background(tone.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(template.name)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(WTheme.ink)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if let updated = template.updatedAt {
                            Text(WFormat.relative(updated))
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(WTheme.inkTertiary)
                        }
                    }
                    if let subject = template.subject, !subject.isEmpty {
                        Text(EmailTemplate.tinted(subject))
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(WTheme.inkSecondary)
                            .lineLimit(1)
                    }
                    Text(EmailTemplate.tinted(template.listSnippet))
                        .font(.system(size: 13.5))
                        .foregroundStyle(WTheme.inkTertiary)
                        .lineLimit(2)
                }
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(MoreRowPressStyle())
        .accessibilityAddTraits(isOpen(template) ? .isSelected : [])
        .listRowBackground(Rectangle().fill(isOpen(template) ? AnyShapeStyle(WTheme.accentSoft) : AnyShapeStyle(GroupedSurface.card)))
        .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 66 }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canWrite {
                Button { pendingDelete = template } label: { Label("Delete", systemImage: "trash") }
                    .tint(WTheme.negative)
                Button { duplicate(template) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                    .tint(WTheme.accent)
            }
        }
        .contextMenu {
            Button { UIPasteboard.general.string = template.copyText } label: { Label("Copy text", systemImage: "doc.on.doc") }
            if canWrite {
                Button { sheet = .edit(template) } label: { Label("Edit", systemImage: "pencil") }
                Button { duplicate(template) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                Button(role: .destructive) { pendingDelete = template } label: { Label("Delete", systemImage: "trash") }
            }
        }
    }

    private func duplicate(_ template: EmailTemplate) {
        action.run({
            try await store.duplicate(env.api, template: template)
            duplicated += 1
        }, in: env.session.currentOrgID, announce: false)
    }

    private func delete(_ template: EmailTemplate) {
        action.run({
            try await store.delete(env.api, template: template)
            if selectedTemplate?.id == template.id { selectedTemplate = nil }
            if openTemplate?.id == template.id { openTemplate = nil }
        }, in: env.session.currentOrgID, announce: false)
    }
}

extension EmailTemplate {
    /// The body as one line for a list row, from the plain version or the formatted one.
    @MainActor var listSnippet: String {
        let text = copyText.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? (subject?.isEmpty == false ? subject! : "No content") : text
    }

    /// What "Copy text" puts on the clipboard: the plain version, or the formatted one as words.
    @MainActor var copyText: String {
        if let plain = bodyPlain, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return plain }
        if let html = bodyHTML, !html.isEmpty { return EmailPlainText.from(html: html) }
        return ""
    }
}

// MARK: - Detail

/// One template with preview, server-rendered sample values, copy review and actions; reloads on a teammate's change and says when deleted.
struct TemplateDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeDetail) private var closeDetail
    let store: TemplatesStore

    @State private var template: EmailTemplate
    @State private var missing = false
    @State private var values: [String: String] = [:]
    @State private var rendered: TemplateRenderResult?
    @State private var showPlain = false
    @State private var editing = false
    @State private var copying = false
    @State private var confirmDelete = false
    @State private var copied = 0
    @State private var action = WorkspaceAction()

    init(store: TemplatesStore, template: EmailTemplate) {
        self.store = store
        _template = State(initialValue: template)
    }

    private var canWrite: Bool { env.session.canAct(.manageCampaigns) }
    private var fields: [String] { template.mergeFields }

    private var subject: String { rendered?.subject ?? template.subject ?? "" }
    private var html: String { rendered?.bodyHTML ?? template.bodyHTML ?? "" }
    private var plain: String { rendered?.bodyPlain ?? template.bodyPlain ?? "" }

    var body: some View {
        Group {
            if missing {
                ContentUnavailableView("Template deleted", systemImage: "trash",
                                       description: Text("Someone removed this template from the workspace."))
            } else {
                content
            }
        }
        .background(GroupedSurface.page)
        .navigationTitle(template.name)
        .surfaceTitleDisplayMode()
        .toolbarBackground(GroupedSurface.page, for: .navigationBar)
        .toolbar {
            if !missing {
                ToolbarItem(placement: .topBarTrailing) { ResourceViewers(resource: "template:\(template.id)") }
                if canWrite {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Edit") { editing = true }
                    }
                }
            }
        }
        .presenceResource("template:\(template.id)")
        .sheet(isPresented: $editing) {
            TemplateEditorSheet(template: template) { updated in
                template = updated
                rendered = nil
                store.upsert(updated)
            }
        }
        .sheet(isPresented: $copying) {
            NavigationStack {
                CopyToWorkspaces(subject: .templates(initial: [WorkspaceCopyNamed(id: template.id, name: template.name)]),
                                 presentedInSheet: true)
            }
        }
        .confirmationDialog("Delete “\(template.name)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete template", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Teammates lose it from the reply composer. Campaign steps that already used it keep their copy.")
        }
        .workspaceAction(action)
        .sensoryFeedback(.success, trigger: copied)
        .task { await refresh() }
        .onChange(of: env.realtime.pulse(for: .templates)) { Task { await refresh() } }
    }

    private var content: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Subject").font(.system(size: 12.5, weight: .medium)).foregroundStyle(WTheme.inkTertiary)
                    Text(subject.isEmpty ? "No subject" : subject)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(subject.isEmpty ? WTheme.inkTertiary : WTheme.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if !fields.isEmpty {
                        ScrollView(.horizontal) { MergeFieldChips(fields: fields) }.scrollIndicators(.hidden)
                    }
                    if let updated = template.updatedAt {
                        Text("Edited \(WFormat.relative(updated))").font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary)
                    }
                }
                .padding(.vertical, 4)
            }
            Section {
                if !html.isEmpty, !plain.isEmpty {
                    Picker("Version", selection: $showPlain) {
                        Text("Formatted").tag(false)
                        Text("Plain text").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
                if !html.isEmpty, !showPlain || plain.isEmpty {
                    HTMLBodyView(html: html).frame(height: 360)
                        .listRowInsets(EdgeInsets())
                } else if !plain.isEmpty {
                    Text(EmailTemplate.tinted(plain)).font(.system(size: 15.5)).lineSpacing(3).textSelection(.enabled)
                } else {
                    Text("This template has no body yet.").foregroundStyle(WTheme.inkTertiary)
                }
            } header: {
                Text(rendered == nil ? "Message" : "Filled in")
            }
            if !fields.isEmpty {
                Section {
                    ForEach(fields, id: \.self) { field in
                        TextField(EmailTemplate.fieldLabel(field), text: Binding(
                            get: { values[field] ?? "" }, set: { values[field] = $0; rendered = nil }
                        ))
                        .textInputAutocapitalization(.never)
                    }
                    WorkspaceButton("Fill in", symbol: "wand.and.rays") {
                        let filled = values.filter { !$0.value.isEmpty }
                        rendered = try await env.api.post("templates/\(template.id)/render", body: TemplateRenderBody(variables: filled))
                    }
                    if rendered != nil {
                        Button("Show the template", systemImage: "arrow.uturn.backward") { rendered = nil }
                    }
                } header: {
                    Text("Try it with values")
                } footer: {
                    Text("Fields left blank render as nothing, as they would for a contact without that value.")
                }
            }
            ContentReview(data: template.document)
            Section {
                Button {
                    UIPasteboard.general.string = rendered.map { $0.bodyPlain ?? "" }.flatMap { $0.isEmpty ? nil : $0 } ?? template.copyText
                    copied += 1
                } label: { Label("Copy text", systemImage: "doc.on.doc") }
                if canWrite {
                    Button { duplicate() } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
                }
                if env.session.memberships.count > 1 {
                    Button { copying = true } label: { Label("Copy to workspaces", systemImage: "square.on.square.dashed") }
                }
            }
            if canWrite {
                Section {
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete template", systemImage: "trash") }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableMargins()
        .refreshable { await refresh() }
    }

    private func refresh() async {
        do {
            let fresh: EmailTemplate = try await env.api.get("templates/\(template.id)")
            if fresh.updatedAt != template.updatedAt { rendered = nil }
            template = fresh
            missing = false
        } catch APIError.server(status: 404, _) {
            missing = true
            store.remove(template.id)
        } catch {}
    }

    private func duplicate() {
        action.run({
            try await store.duplicate(env.api, template: template)
            copied += 1
        }, in: env.session.currentOrgID, announce: false)
    }

    private func delete() {
        action.run({
            try await store.delete(env.api, template: template)
            if let closeDetail { closeDetail() } else { dismiss() }
        }, in: env.session.currentOrgID, announce: false)
    }
}

/// Drag the templates into the order the reply composer lists them, saved in one request.
private struct TemplateOrderView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    let store: TemplatesStore
    @State private var rows: [EmailTemplate] = []
    @State private var action = WorkspaceAction()

    var body: some View {
        List {
            Section {
                ForEach(rows) { template in
                    Text(template.name).lineLimit(1)
                }
                .onMove { rows.move(fromOffsets: $0, toOffset: $1) }
            } footer: {
                Text("The reply composer and campaign editor list templates in this order for everyone.")
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Reorder templates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    action.run({
                        try await store.reorder(env.api, ids: rows.map(\.id))
                        dismiss()
                    }, in: env.session.currentOrgID, announce: false)
                }
                .disabled(rows.map(\.id) == store.templates.map(\.id) || action.busy)
            }
        }
        .interactiveDismissDisabled(rows.map(\.id) != store.templates.map(\.id))
        .workspaceAction(action)
        .onAppear { if rows.isEmpty { rows = store.templates } }
    }
}

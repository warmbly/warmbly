import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Adding contacts as a stepped onboarding flow wearing the same sky air as the
/// campaign create flow and sign-in: pick how (one contact, paste a list or a small
/// file), enter the details, then optionally file into labels and campaigns.
/// Opened from a campaign's leads or a segment, it adds one contact to that list only.
/// Large files and spreadsheets go through the background import under the contacts More menu.
struct ContactAddFlow: View {
    private enum Page: Int, CaseIterable {
        case method, details, organize

        var icon: String {
            switch self {
            case .method: "person.badge.plus"
            case .details: "square.and.pencil"
            case .organize: "tag.fill"
            }
        }

        var skyLabel: String {
            switch self {
            case .method: "Add contacts"
            case .details: "Their details"
            case .organize: "Organize them"
            }
        }
    }

    private enum Mode { case single, paste, importFile }
    private enum Field: Hashable { case email, first, last, company, phone, social, paste, customName(UUID), customValue(UUID) }

    /// A frozen request waiting on the member's confirmation, with what it will do in words.
    private struct Review: Identifiable {
        let id = UUID()
        let request: ContactCreateRequest
        let title: String
        let message: String
        let action: String
    }

    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    let store: ContactsStore
    let categoryStore: ContactCategoryStore
    /// The campaign or segment this was opened from; nil for the contacts list.
    let context: ContactAddContext?
    let onCreated: ([Contact]) -> Void

    init(store: ContactsStore, categoryStore: ContactCategoryStore, context: ContactAddContext? = nil,
         onCreated: @escaping ([Contact]) -> Void) {
        self.store = store
        self.categoryStore = categoryStore
        self.context = context
        self.onCreated = onCreated
        _page = State(initialValue: context == nil ? .method : .details)
    }

    @State private var page = Page.method
    @State private var direction = 1.0
    @State private var mode = Mode.single

    @State private var email = ""
    @State private var firstName = ""
    @State private var lastName = ""
    @State private var company = ""
    @State private var phone = ""
    @State private var pasted = ""
    @State private var socialChannel = "linkedin"
    @State private var socialHandle = ""
    /// Only ever what the member picks; nothing here suggests or defaults a basis.
    @State private var socialBasis: String?
    @State private var customFields: [CustomFieldRow] = []

    @State private var showImporter = false
    @State private var csv: ContactCSV?
    @State private var mapping: [ContactColumnTarget] = []
    @State private var importError: String?

    @State private var categoryIDs: Set<String> = []
    @State private var campaignIDs: Set<String> = []

    @State private var busy = false
    @State private var errorMessage: String?
    @State private var errorPulse = 0
    @State private var review: Review?
    /// A new add while an earlier one may have gone through, frozen as the reviewed start-over it would be.
    @State private var blocked: ContactCreateRequest?
    /// The exact tap a fresh sign-in reruns, under the key it first went out with.
    @State private var reauthRequest: ContactCreateRequest?
    @State private var ambienceReady = false
    @State private var badgeAppeared = false

    @FocusState private var focused: Field?

    /// A context adds exactly one contact, so it starts on the details.
    private var pages: [Page] { context == nil ? Page.allCases : [.details, .organize] }
    private var stepIndex: Int { pages.firstIndex(of: page) ?? 0 }
    private var isLastPage: Bool { page == pages.last }

    private var normalizedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var singleEmailValid: Bool { ComposeEmailAddress.isValid(normalizedEmail) }

    private var pastePreview: ContactQuickAddPreview { ContactPasteList.parse(pasted) }
    private var pasteProblem: String? { ContactPasteList.problem(pasted, pastePreview) }

    private var mappingProblem: String? { csv?.mappingProblem(mapping) }
    private var filePreview: ContactQuickAddPreview { csv?.preview(mapping) ?? ContactQuickAddPreview() }

    private var socialSpec: ContactSocialChannel { ContactSocialChannel.named(socialChannel) }
    private var socialProblem: String? { ContactSocialHandle.problem(socialSpec, socialHandle) }

    /// The one optional handle, sent as the dashboard's new-contact form sends it.
    private var socialWrite: [String: ContactSocialWrite]? {
        let handle = socialHandle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !handle.isEmpty, socialProblem == nil else { return nil }
        return [socialChannel: ContactSocialWrite(handle: handle, consentBasis: socialSpec.bases.contains(socialBasis ?? "") ? socialBasis : nil)]
    }

    /// Unnamed, invalid, repeated or empty fields are refused rather than dropped.
    private var customProblem: String? {
        var seen = Set<String>()
        for row in customFields {
            let name = ContactFieldName.normalized(row.key)
            let value = row.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty {
                if !value.isEmpty { return String(localized: "Name every custom field you filled in, or remove it.") }
                continue
            }
            if let problem = ContactFieldName.problem(name) { return problem }
            guard seen.insert(name.lowercased()).inserted else { return String(localized: "“\(name)” is listed twice. Keep one of them.") }
            if value.isEmpty { return String(localized: "“\(name)” has no value. Fill it in or remove the field.") }
        }
        return nil
    }

    private var customWrite: [String: String]? {
        var out: [String: String] = [:]
        for row in customFields {
            let name = ContactFieldName.normalized(row.key)
            let value = row.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !value.isEmpty { out[name] = value }
        }
        return out.isEmpty ? nil : out
    }

    private var readyToSubmit: Bool {
        switch mode {
        case .single: singleEmailValid && socialProblem == nil && customProblem == nil
        case .paste: pastePreview.count > 0 && pasteProblem == nil
        case .importFile: csv != nil && mappingProblem == nil && filePreview.count > 0
        }
    }

    private var addCount: Int {
        switch mode {
        case .single: singleEmailValid ? 1 : 0
        case .paste: pastePreview.count
        case .importFile: filePreview.count
        }
    }

    private var campaignsReadable: Bool { ContactBulkAccess(session: env.session).campaigns }

    var body: some View {
        ZStack(alignment: .bottom) {
            SkyBackdrop()
            VStack(spacing: 0) {
                topBar
                skyArea
                sheet
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: page)
        .sensoryFeedback(.error, trigger: errorPulse)
        .interactiveDismissDisabled(busy)
        .task {
            try? await Task.sleep(for: .milliseconds(480))
            withAnimation(.easeIn(duration: 0.7)) { ambienceReady = true }
        }
        .task(id: env.session.currentOrgID) { await categoryStore.load(env.api) }
        .task(id: env.session.currentOrgID) {
            // Other campaigns are offered only from the contacts list, to a member who can see them.
            if context == nil, campaignsReadable { await store.loadCampaignOptions(env.api) }
        }
        // Labels and campaigns picked here belong to the workspace they were read in.
        .onChange(of: env.session.currentOrgID) { if !busy { dismiss() } }
        .onChange(of: env.session.user?.id) { if !busy { dismiss() } }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.commaSeparatedText, .tabSeparatedText, .plainText, .text],
            allowsMultipleSelection: false
        ) { result in
            handleImport(result)
        }
        .alert("Couldn't read that file", isPresented: Binding(
            get: { importError != nil }, set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(importError ?? "") }
        .alert("Couldn't add contacts", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
        .confirmationDialog(review?.title ?? "", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), titleVisibility: .visible, presenting: review) { pending in
            Button(pending.action) { Task { await send(pending.request) } }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(pending.message)
        }
        .confirmationDialog("An earlier add may have gone through", isPresented: Binding(
            get: { blocked != nil }, set: { if !$0 { blocked = nil } }
        ), titleVisibility: .visible, presenting: blocked) { request in
            Button("Send as a new add") { Task { await proceed(request) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Warmbly couldn't confirm whether an earlier add went through. Check the contacts list first. Sending a new add writes what you entered now, and an address that is already a contact is updated with it.")
        }
        .sheet(isPresented: Binding(get: { reauthRequest != nil }, set: { if !$0 { reauthRequest = nil } })) {
            ReauthSheet(reason: "Adding contacts needs a recent sign-in.", actionTitle: "Confirm and add") {
                guard let request = reauthRequest else { return }
                reauthRequest = nil
                Task { await send(request) }
            }
        }
    }

    private var pageTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: direction > 0 ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: direction > 0 ? .leading : .trailing).combined(with: .opacity)
        )
    }

    // MARK: Sky chrome

    private var topBar: some View {
        HStack(spacing: 12) {
            if stepIndex > 0 {
                Button { goBack() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(.white.opacity(0.16), in: Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(busy)
                .transition(.opacity.combined(with: .scale(scale: 0.7)))
            }
            HStack(spacing: 8) {
                WarmblyLogo().fill(.white).frame(width: 27, height: 28)
                Text(context == nil ? "New contacts" : "New contact")
                    .font(.system(size: 20, weight: .heavy))
                    .tracking(-0.4)
                    .foregroundStyle(.white)
                    .fixedSize()
            }
            .shadow(color: Color(hex: 0x0C4A6E).opacity(0.25), radius: 8, y: 3)
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 34, height: 34)
                    .background(.white.opacity(0.16), in: Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(busy)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .animation(.spring(response: 0.45, dampingFraction: 0.86), value: page)
    }

    private var skyArea: some View {
        ZStack {
            Color.clear.contentShape(Rectangle()).onTapGesture { focused = nil }
            if ambienceReady { HeroFlightScene().transition(.opacity) }
            pageBadge
                .scaleEffect(badgeAppeared ? 1 : 0.9)
                .opacity(badgeAppeared ? 1 : 0)
        }
        .frame(maxWidth: .infinity, minHeight: 40, maxHeight: .infinity)
        .animation(.spring(response: 0.5, dampingFraction: 0.85), value: page)
        .onAppear {
            withAnimation(.spring(response: 0.7, dampingFraction: 0.75).delay(0.05)) { badgeAppeared = true }
        }
    }

    private var pageBadge: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(.white.opacity(0.16))
                Circle().strokeBorder(.white.opacity(0.3), lineWidth: 1)
                Image(systemName: page.icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: 54, height: 54)
            VStack(spacing: 4) {
                Text(page.skyLabel)
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundStyle(.white)
                    .contentTransition(.opacity)
                Text("Step \(stepIndex + 1) of \(pages.count)")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.7))
                    .contentTransition(.numericText())
            }
            segments
        }
        .padding(.vertical, 16)
        .shadow(color: Color(hex: 0x0C4A6E).opacity(0.25), radius: 6, y: 2)
    }

    private var segments: some View {
        HStack(spacing: 6) {
            ForEach(Array(pages.enumerated()), id: \.offset) { index, segment in
                Capsule()
                    .fill(.white.opacity(index <= stepIndex ? 0.95 : 0.3))
                    .frame(width: segment == page ? 26 : 14, height: 4)
            }
        }
    }

    // MARK: Sheet

    private var sheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Always a ScrollView: ViewThatFits swaps identities when the
            // keyboard shrinks the space, which destroys the focused field.
            ScrollView { pageContent }
                .disabled(busy)
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            footer
        }
        .frame(maxWidth: .infinity)
        .background(
            UnevenRoundedRectangle(topLeadingRadius: 28, topTrailingRadius: 28, style: .continuous)
                .fill(Color(.systemBackground))
                .ignoresSafeArea(edges: .bottom)
        )
    }

    @ViewBuilder
    private var pageContent: some View {
        Group {
            switch page {
            case .method: methodPage
            case .details: detailsPage
            case .organize: organizePage
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .transition(pageTransition)
        .id(page)
    }

    private func pageTitle(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 22, weight: .bold))
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 4)
    }

    // MARK: Method page

    private var methodPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            pageTitle("How do you want to add?", "One at a time, paste a list, or import a file.")
            methodTile(
                mode: .single,
                icon: "person.fill",
                title: "Add one contact",
                detail: "Name, company, phone, custom fields and a social profile."
            )
            methodTile(
                mode: .paste,
                icon: "list.bullet.rectangle.fill",
                title: "Paste a list",
                detail: "Drop in many emails at once."
            )
            methodTile(
                mode: .importFile,
                icon: "doc.text.fill",
                title: "Import a file",
                detail: csv == nil ? "Upload a CSV and map the columns." : "\(filePreview.count.formatted()) contacts ready."
            )
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("UTF-8 CSV or TSV, up to 2 MB and 1,000 rows. Bigger files, spreadsheets and social profile columns: More > Import and export.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 2)
        }
    }

    private func methodTile(mode tileMode: Mode, icon: String, title: String, detail: String) -> some View {
        let selected = mode == tileMode
        return Button {
            withAnimation(.snappy) { mode = tileMode }
        } label: {
            HStack(spacing: 13) {
                ZStack {
                    Circle().fill(selected ? AnyShapeStyle(WTheme.accent) : AnyShapeStyle(Tone.slate.background))
                    Image(systemName: icon)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(selected ? Color.white : Color.secondary)
                }
                .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(selected ? WTheme.accent : Color(.tertiaryLabel))
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(selected ? WTheme.accent.opacity(0.6) : Color(.separator).opacity(0.3), lineWidth: selected ? 1.5 : 1)
            )
        }
        .buttonStyle(TapScaleStyle())
    }

    // MARK: Details page

    @ViewBuilder
    private var detailsPage: some View {
        if mode == .single {
            VStack(alignment: .leading, spacing: 12) {
                pageTitle("Who is it?", "Email is required. Everything else is optional.")
                if let context { contextBadge(context) }
                field("Email", text: $email, field: .email, keyboard: .emailAddress, lower: true)
                if !email.isEmpty, !singleEmailValid {
                    Text("Enter one address, like jane@acme.com.").font(.footnote).foregroundStyle(WTheme.negative)
                }
                HStack(spacing: 10) {
                    field("First name", text: $firstName, field: .first)
                    field("Last name", text: $lastName, field: .last)
                }
                field("Company", text: $company, field: .company)
                field("Phone", text: $phone, field: .phone, keyboard: .phonePad)
                socialFields
                customFieldsEditor
                Text("If this address is already a contact, Warmbly updates that contact instead of adding a second one: what you fill in replaces their details, empty fields keep what they have, and custom fields are merged.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
        } else if mode == .paste {
            VStack(alignment: .leading, spacing: 12) {
                pageTitle("Paste your list", "One email per line, or separated by commas.")
                ZStack(alignment: .topLeading) {
                    if pasted.isEmpty {
                        // `verbatim:` so SwiftUI doesn't markdown-autolink the
                        // sample emails into blue links that ignore the color;
                        // a concrete light gray at the TextEditor's text origin.
                        Text(verbatim: "jane@acme.com\njohn@globex.com")
                            .font(.body)
                            .foregroundStyle(Color(.systemGray3))
                            .padding(.horizontal, 15)
                            .padding(.top, 14)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $pasted)
                        .focused($focused, equals: .paste)
                        .font(.body)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(minHeight: 150)
                }
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                previewSummary(pastePreview, problem: pasteProblem, empty: "No emails detected yet")
            }
        } else {
            importMappingPage
        }
    }

    private func contextBadge(_ context: ContactAddContext) -> some View {
        Label(context.badge, systemImage: context.kind == .campaign ? "paperplane.fill" : "person.2.fill")
            .font(.footnote.weight(.medium))
            .foregroundStyle(WTheme.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Tone.sky.background, in: Capsule())
            .accessibilityLabel(context.badge)
    }

    /// The count that will be added, and every skipped value with why, so nothing goes missing unseen.
    @ViewBuilder
    private func previewSummary(_ preview: ContactQuickAddPreview, problem: String?, empty: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: preview.count == 0 || problem != nil ? "envelope" : "checkmark.circle.fill")
                    .foregroundStyle(preview.count == 0 || problem != nil ? Color.secondary : WTheme.positive)
                Text(preview.count == 0 ? empty : "\(preview.count.formatted()) email\(preview.count == 1 ? "" : "s") to add")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            if let problem {
                Text(problem).font(.footnote).foregroundStyle(WTheme.negative)
            }
            if let skipped = preview.skippedSummary {
                Text(skipped).font(.footnote).foregroundStyle(WTheme.warning)
            }
            if preview.count > 0 {
                Text("Addresses already in your contacts are updated, not added twice.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Custom fields

    private var customFieldsEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach($customFields) { $row in
                HStack(spacing: 8) {
                    TextField("Field name", text: $row.key)
                        .focused($focused, equals: .customName(row.id))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .frame(maxWidth: 140)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityLabel("Custom field name")
                    TextField("Value", text: $row.value)
                        .focused($focused, equals: .customValue(row.id))
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityLabel("Value for \(row.key.isEmpty ? "this field" : row.key)")
                    Button {
                        let id = row.id
                        withAnimation(.snappy) { customFields.removeAll { $0.id == id } }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove field")
                }
            }
            Button {
                withAnimation(.snappy) { customFields.append(CustomFieldRow(key: "", value: "")) }
            } label: {
                Label("Add custom field", systemImage: "plus.circle")
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(WTheme.accent)
            if let customProblem {
                Text(customProblem).font(.footnote).foregroundStyle(WTheme.negative)
            } else if !customFields.isEmpty {
                Text("Field names match exactly, including capitals. \(ContactFieldName.rules)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 4)
    }

    // MARK: Optional social profile

    private var socialFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(ContactSocialChannel.known) { channel in
                        Button {
                            guard channel.id != socialChannel else { return }
                            socialChannel = channel.id
                            // A basis belongs to one channel; switching asks again.
                            socialBasis = nil
                        } label: {
                            if channel.id == socialChannel { Label(channel.label, systemImage: "checkmark") } else { Text(channel.label) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(socialSpec.label).font(.subheadline.weight(.medium))
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(WTheme.accent)
                    .padding(.horizontal, 12)
                    .frame(height: 48)
                    .background(Tone.sky.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .accessibilityLabel("Social channel, \(socialSpec.label)")
                TextField(socialSpec.placeholder, text: $socialHandle)
                    .focused($focused, equals: .social)
                    .keyboardType(socialChannel == "whatsapp" ? .phonePad : .default)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body)
                    .padding(.horizontal, 14)
                    .frame(height: 48)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel("\(socialSpec.label) handle, optional")
            }
            if let socialProblem {
                Text(socialProblem).font(.footnote).foregroundStyle(WTheme.negative)
            } else {
                Text(socialHandle.isEmpty ? "Social profile (optional). \(socialSpec.hint)" : socialSpec.hint)
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if socialSpec.consentRequired, !socialHandle.trimmingCharacters(in: .whitespaces).isEmpty {
                Picker("Consent for outreach", selection: $socialBasis) {
                    Text("No consent recorded").tag(String?.none)
                    ForEach(socialSpec.bases, id: \.self) { id in
                        Text(ContactConsentBasis(id: id).label).tag(String?.some(id))
                    }
                }
                .pickerStyle(.menu)
                Text(socialBasis.flatMap { ContactConsentBasis(id: $0).hint }
                    ?? "Campaigns on \(socialSpec.label) only reach contacts with a consent basis. Record one only if you hold it.")
                    .font(.footnote).foregroundStyle(socialBasis == nil ? WTheme.warning : .secondary)
            }
        }
        .padding(.top, 4)
    }

    // MARK: Import mapping page

    private var importMappingPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            pageTitle("Map your columns", mappingSubtitle)
            if let csv {
                Toggle("First row is a header", isOn: Binding(
                    get: { csv.hasHeader },
                    set: { newValue in
                        self.csv?.hasHeader = newValue
                        if let c = self.csv { mapping = c.guessMapping() }
                    }
                ))
                .tint(WTheme.accent)
                .font(.subheadline)

                let headers = csv.displayColumns()
                ForEach(headers.indices, id: \.self) { idx in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(headers[idx]).font(.subheadline.weight(.medium)).lineLimit(1)
                            if let sample = firstSample(idx) {
                                Text(sample).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 8)
                        Menu {
                            ForEach(ContactColumnTarget.allCases, id: \.self) { target in
                                Button {
                                    if mapping.indices.contains(idx) { mapping[idx] = target }
                                } label: {
                                    if mapping.indices.contains(idx), mapping[idx] == target {
                                        Label(target.label, systemImage: "checkmark")
                                    } else {
                                        Text(target.label)
                                    }
                                }
                            }
                        } label: {
                            let target = mapping.indices.contains(idx) ? mapping[idx] : .ignore
                            HStack(spacing: 4) {
                                Text(target == .custom ? (csv.customName(idx) ?? target.label) : target.label)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
                            }
                            .foregroundStyle(target == .ignore ? Color.secondary : WTheme.accent)
                            .padding(.horizontal, 12)
                            .frame(height: 34)
                            .background((target == .ignore ? Tone.slate : Tone.sky).background, in: Capsule())
                        }
                        .accessibilityLabel("\(headers[idx]) maps to \(mapping.indices.contains(idx) ? mapping[idx].label : "Ignore")")
                    }
                    .padding(.vertical, 7)
                    if idx < headers.count - 1 { Divider().opacity(0.4) }
                }
                previewSummary(filePreview, problem: mappingProblem, empty: "No rows to add yet")
                Button("Choose a different file") { showImporter = true }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(WTheme.accent)
                    .frame(minHeight: 44)
            }
        }
    }

    private var mappingSubtitle: String {
        guard let csv else { return "" }
        let total = csv.dataRows.count
        return "\(total.formatted()) row\(total == 1 ? "" : "s"), \(csv.delimiterName)-separated. Custom fields take the header's name."
    }

    private func firstSample(_ idx: Int) -> String? {
        guard let csv else { return nil }
        // The first row that has this cell, so a short first row doesn't hide a column's values.
        let value = csv.dataRows.lazy.compactMap { idx < $0.count && !$0[idx].isEmpty ? $0[idx] : nil }.first
        return value
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case let .success(urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                // Size is checked before anything is read; a file without a reported size is read only up to the limit.
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > ContactCSV.maxBytes {
                    importError = "This file is over 2 MB, the most added here. \(ContactCSV.largeFileAdvice)"
                    return
                }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: ContactCSV.maxBytes + 1) ?? Data()
                let parsed = try ContactCSV.read(data)
                guard !parsed.dataRows.isEmpty else {
                    importError = "That file has a header but no rows to add."
                    return
                }
                mapping = parsed.guessMapping()
                csv = parsed
                if page == .method { advance() }
            } catch {
                importError = error.localizedDescription
            }
        case let .failure(error):
            importError = error.localizedDescription
        }
    }

    private func field(
        _ placeholder: String,
        text: Binding<String>,
        field: Field,
        keyboard: UIKeyboardType = .default,
        lower: Bool = false
    ) -> some View {
        TextField(placeholder, text: text)
            .focused($focused, equals: field)
            .keyboardType(keyboard)
            .textInputAutocapitalization(lower ? .never : .words)
            .autocorrectionDisabled(lower)
            .font(.body)
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: Organize page

    private var organizePage: some View {
        VStack(alignment: .leading, spacing: 16) {
            pageTitle("Organize (optional)", context == nil ? "Label them and drop them straight into a campaign." : "Label them. They're added to the list you came from.")
            if let context {
                VStack(alignment: .leading, spacing: 8) {
                    EyebrowLabel(context.kind == .campaign ? "Campaign" : "Segment")
                    contextBadge(context)
                    Text(context.consequence).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !categoryStore.categories.isEmpty {
                chipGroup(
                    "Labels",
                    items: categoryStore.categories.map { ($0.id, $0.title ?? "Untitled", ContactColor.dot($0.color, seed: $0.id)) },
                    selection: $categoryIDs
                )
            }
            if context == nil, campaignsReadable, !store.campaignOptions.isEmpty {
                chipGroup(
                    "Add to campaign",
                    items: store.campaignOptions.map { ($0.id, $0.name ?? "Campaign", WTheme.accent) },
                    selection: $campaignIDs
                )
                if !campaignIDs.isEmpty {
                    Text("Running campaigns can start emailing them in their next sending window. You'll confirm before anything is added.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if context == nil, categoryStore.categories.isEmpty, store.campaignOptions.isEmpty {
                Text("No labels or campaigns yet. You can add \(addCount.formatted()) contact\(addCount == 1 ? "" : "s") now and organize later.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let banner = pendingBanner {
                Label(banner, systemImage: "questionmark.circle")
                    .font(.footnote)
                    .foregroundStyle(WTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// What is known about an earlier add in this workspace that never got an answer.
    private var pendingBanner: String? {
        ContactCreateSender.retry(owner: env.session.workspaceOwner).banner
    }

    private func chipGroup(_ title: String, items: [(String, String, Color)], selection: Binding<Set<String>>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            EyebrowLabel(title)
            WrapChips(items: items, selection: selection)
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.5)
            Button {
                if isLastPage {
                    Task { await submit() }
                } else if page == .method, mode == .importFile, csv == nil {
                    showImporter = true
                } else {
                    advance()
                }
            } label: {
                HStack(spacing: 8) {
                    if busy { ProgressView().tint(.white) }
                    Text(footerTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .contentTransition(.numericText())
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(footerEnabled ? AnyShapeStyle(WTheme.accent) : AnyShapeStyle(Color(.tertiarySystemFill)), in: Capsule())
                .foregroundStyle(footerEnabled ? Color.white : Color.secondary)
            }
            .buttonStyle(TapScaleStyle())
            .disabled(!footerEnabled || busy)
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
    }

    private var footerTitle: String {
        if isLastPage { return addCount > 0 ? "Add \(addCount.formatted()) contact\(addCount == 1 ? "" : "s")" : "Add contacts" }
        if page == .method, mode == .importFile, csv == nil { return "Choose a file" }
        return "Continue"
    }

    private var footerEnabled: Bool {
        switch page {
        case .method: return true
        case .details: return readyToSubmit
        case .organize: return readyToSubmit
        }
    }

    // MARK: Navigation + submit

    private func goBack() {
        guard stepIndex > 0, !busy else { return }
        direction = -1
        focused = nil
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { page = pages[stepIndex - 1] }
    }

    private func advance() {
        guard stepIndex < pages.count - 1 else { return }
        direction = 1
        focused = nil
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { page = pages[stepIndex + 1] }
    }

    /// The bodies exactly as reviewed; categories and campaigns apply to every one.
    private func reviewedBodies() -> [ContactCreateBody] {
        let cats = categoryIDs.isEmpty ? nil : categoryIDs.sorted()
        // A context names its own list only; other campaigns are never attached from one.
        let camps = context == nil && campaignsReadable && !campaignIDs.isEmpty ? campaignIDs.sorted() : nil
        var bodies: [ContactCreateBody]
        switch mode {
        case .single:
            var body = ContactCreateBody(
                firstName: firstName.trimmingCharacters(in: .whitespacesAndNewlines),
                lastName: lastName.trimmingCharacters(in: .whitespacesAndNewlines),
                email: normalizedEmail,
                company: company.trimmingCharacters(in: .whitespacesAndNewlines),
                phone: phone.trimmingCharacters(in: .whitespacesAndNewlines),
                social: socialWrite
            )
            body.customFields = customWrite
            bodies = [body]
        case .paste:
            bodies = pastePreview.bodies
        case .importFile:
            bodies = filePreview.bodies
        }
        for idx in bodies.indices {
            bodies[idx].categories = cats
            bodies[idx].campaigns = camps
            context?.apply(to: &bodies[idx])
        }
        return bodies
    }

    private func submit() async {
        guard readyToSubmit, !busy else { return }
        errorMessage = nil
        let bodies = reviewedBodies()
        let summary = bodies.count == 1 ? "Adding \(bodies[0].email)" : "Adding \(bodies.count.formatted()) contacts"
        let plan: ContactCreatePlan
        do {
            plan = try await ContactCreatePlan.freeze(bodies, context: context, summary: summary, env: env)
        } catch {
            fail(error)
            return
        }
        guard let request = ContactCreateSender.request(plan, retry: ContactCreateSender.retry(owner: plan.scope.owner)) else {
            fail(WorkspaceIssue(WorkspaceAsk<Void>.outdated))
            return
        }
        // A new add while an earlier one may have gone through is only ever sent behind its own confirmation.
        if request.tap.startsOver {
            blocked = request
            return
        }
        // The same reviewed bytes again only ask for the earlier answer.
        if request.tap.replays {
            await send(request)
            return
        }
        await proceed(request)
    }

    /// Asks first whenever the add attaches to a campaign or segment, or updates a contact that already exists.
    private func proceed(_ request: ContactCreateRequest) async {
        let plan = request.plan
        var lines: [String] = []
        var title = ""
        var action = "Add"
        if let context = plan.context {
            title = context.confirmTitle
            action = "Add to \(context.name)"
            lines.append(context.consequence)
        } else if !campaignIDs.isEmpty, campaignsReadable {
            let names = store.campaignOptions.filter { campaignIDs.contains($0.id) }.map { $0.name ?? "Campaign" }
            title = names.count == 1 ? "Add to \(names[0])?" : "Add to \(names.count) campaigns?"
            action = "Add \(plan.count == 1 ? "contact" : "\(plan.count.formatted()) contacts")"
            lines.append("They become leads of \(names.joined(separator: ", ")). Running campaigns can email them in their next sending window. Someone already a lead keeps their progress, and an unsubscribed address stays unsubscribed.")
        }
        if mode == .single, let existing = await existingContact(normalizedEmail, plan: plan) {
            if title.isEmpty {
                title = "Update an existing contact?"
                action = "Update contact"
            }
            let name = existing.hasName ? " (\(existing.displayName))" : ""
            lines.insert("\(normalizedEmail) is already a contact\(name). This updates them: what you filled in replaces their details, empty fields keep what they have, custom fields merge and labels are added.", at: 0)
        }
        guard !lines.isEmpty else {
            await send(request)
            return
        }
        review = Review(request: request, title: title, message: lines.joined(separator: "\n\n"), action: action)
    }

    /// The contact this address already belongs to, read in the plan's workspace; nil when none or it can't be read.
    private func existingContact(_ address: String, plan: ContactCreatePlan) async -> Contact? {
        guard ContactBulkAccess(session: env.session).read else { return nil }
        busy = true
        defer { busy = false }
        let rows: [Contact]? = try? await plan.scope.run {
            let page: ContactSearchPage = try await env.api.post("contacts/search", body: ContactSearchBody(query: address), query: ["limit": "10"])
            return page.data
        }
        guard await plan.scope.isCurrent(env) else { return nil }
        return rows?.first { ($0.email ?? "").lowercased() == address }
    }

    /// One flight: the tapped bytes and key, every part of the review re-checked before and after the request.
    private func send(_ request: ContactCreateRequest) async {
        guard !busy else { return }
        let retry = ContactCreateSender.retry(owner: request.plan.scope.owner)
        busy = true
        defer { busy = false }
        do {
            let created = try await ContactCreateSender.send(request, retry: retry, env: env)
            if context == nil { await store.absorb(created, api: env.api) }
            dismiss()
            onCreated(created)
        } catch let error as APIError where error.code == "reauth_required" {
            reauthRequest = request
        } catch {
            // Everything typed stays, so the member can fix it, check, or send the same request again.
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        errorMessage = error.localizedDescription
        errorPulse += 1
    }
}

/// Left-aligned wrapping layout for chips that flow onto new rows as needed.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// A simple wrapping row of selectable chips (categories / campaigns).
private struct WrapChips: View {
    let items: [(String, String, Color)]
    @Binding var selection: Set<String>

    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(items, id: \.0) { id, label, color in
                let on = selection.contains(id)
                Button {
                    if on { selection.remove(id) } else { selection.insert(id) }
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(color).frame(width: 8, height: 8)
                        Text(label).font(.subheadline.weight(.medium)).lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background((on ? Tone.sky : Tone.slate).background, in: Capsule())
                    .foregroundStyle(on ? WTheme.accent : Color.primary)
                    .overlay(Capsule().strokeBorder(on ? WTheme.accent.opacity(0.5) : Color.clear, lineWidth: 1))
                }
                .buttonStyle(TapScaleStyle())
            }
        }
    }
}

import SwiftUI

/// Advanced criteria sheet for the contacts browser. Flat, inbox-style layout
/// (eyebrow captions + hairline rows, no boxy cards) built on a lazy List so it
/// opens instantly: single-select criteria are compact dropdown menus, ranges
/// use themed steppers, dates reveal a compact picker, custom fields swipe to
/// delete. Edits a local draft and commits on Apply.
struct ContactFiltersSheet: View {
    @Environment(\.dismiss) private var dismiss

    let categories: [ContactCategory]
    let initial: ContactAdvancedFilters
    /// Custom-field keys the list can be sorted on.
    let customFieldKeys: [String]
    /// Segments and campaigns to filter by; nil hides a list the member cannot read.
    let options: ContactCriteriaOptions?
    /// A lead list's own campaign: campaigns are not offered and lead criteria always apply.
    let fixedCampaign: String?
    /// Whether the sheet offers a lead status; a lead list picks it from its drawer instead.
    let offersLeadStatus: Bool
    let onApply: (ContactAdvancedFilters) -> Void

    @State private var draft: ContactAdvancedFilters

    init(
        categories: [ContactCategory],
        initial: ContactAdvancedFilters,
        customFieldKeys: [String] = [],
        options: ContactCriteriaOptions? = nil,
        fixedCampaign: String? = nil,
        offersLeadStatus: Bool = true,
        onApply: @escaping (ContactAdvancedFilters) -> Void
    ) {
        self.categories = categories
        self.initial = initial
        self.customFieldKeys = customFieldKeys
        self.options = options
        self.fixedCampaign = fixedCampaign
        self.offersLeadStatus = offersLeadStatus
        self.onApply = onApply
        _draft = State(initialValue: initial.normalized(fixedCampaign: fixedCampaign))
    }

    /// Lead criteria apply only with exactly one campaign in play.
    private var leadCampaign: String? { draft.leadCampaign(fixed: fixedCampaign) }

    /// Built-in sorts, then every custom field (and a saved one no longer listed).
    private var sortRow: some View {
        HStack {
            Text("Sort by").font(.system(size: 15)).foregroundStyle(WTheme.ink)
            Spacer(minLength: 8)
            Menu {
                ForEach(ContactSort.allCases, id: \.self) { sort in
                    Button {
                        draft.sortBy = sort
                        draft.customSort = nil
                    } label: {
                        if draft.customSort == nil, draft.sortBy == sort { Label(sort.label, systemImage: "checkmark") } else { Text(sort.label) }
                    }
                }
                let keys = ContactSortFieldKeys.merge(customFieldKeys, current: draft.customSort)
                if !keys.isEmpty {
                    Section("Custom fields") {
                        ForEach(keys, id: \.self) { key in
                            Button {
                                draft.sortBy = .createdAt
                                draft.customSort = key
                            } label: {
                                if draft.customSort == key { Label(key, systemImage: "checkmark") } else { Text(key) }
                            }
                        }
                    }
                }
            } label: {
                FilterValueChip(text: draft.sortLabel)
            }
        }
        .frame(minHeight: 34)
    }

    var body: some View {
        NavigationStack {
            List {
                eyebrow("Sort")
                item { sortRow }
                item {
                    let order = draft.orderLabels
                    menuRow(
                        "Order",
                        value: draft.reverse ? order.reversed : order.natural,
                        options: [(order.natural, !draft.reverse), (order.reversed, draft.reverse)]
                    ) { picked in draft.reverse = (picked == order.reversed) }
                }

                eyebrow("Filter")
                item {
                    menuRow(
                        "Subscription",
                        value: subLabel,
                        options: [("Any", draft.subscribed == nil), ("Subscribed", draft.subscribed == true), ("Unsubscribed", draft.subscribed == false)]
                    ) { picked in
                        switch picked {
                        case "Subscribed": draft.subscribed = true
                        case "Unsubscribed": draft.subscribed = false
                        default: draft.subscribed = nil
                        }
                    }
                }
                item {
                    menuRow(
                        "Verification",
                        value: draft.verification?.filterLabel ?? "Any",
                        options: [("Any", draft.verification == nil)] + ContactVerification.allCases.map { ($0.filterLabel, draft.verification == $0) }
                    ) { picked in
                        draft.verification = ContactVerification.allCases.first { $0.filterLabel == picked }
                    }
                }
                item {
                    pickRow("Email provider", summary: summarize(draft.mailHosts, ContactMailHost.label)) {
                        ContactMultiPickList(
                            title: "Email provider",
                            footer: "Contacts whose inbox is hosted by any of these.",
                            items: ContactMailHost.known.map { ($0.id, $0.label) } + [(ContactMailHost.undetected, ContactMailHost.undetectedLabel)],
                            selection: $draft.mailHosts
                        )
                    }
                }
                if !categories.isEmpty {
                    item { categoriesRow }
                }
                if let segments = options?.segments, !segments.isEmpty || !draft.segmentIDs.isEmpty {
                    item {
                        pickRow("Segments", summary: summarize(draft.segmentIDs) { options?.segmentName($0) ?? "Segment" }) {
                            ContactMultiPickList(
                                title: "Segments",
                                footer: "Contacts must be in every selected segment.",
                                items: merged(segments.map { ($0.id, $0.title) }, chosen: draft.segmentIDs, placeholder: "Segment no longer listed"),
                                selection: $draft.segmentIDs
                            )
                        }
                    }
                }
                if fixedCampaign == nil, let campaigns = options?.campaigns {
                    item {
                        pickRow("Campaigns", summary: summarize(draft.campaignIDs) { options?.campaignName($0) ?? "Campaign" }) {
                            ContactMultiPickList(
                                title: "Campaigns",
                                footer: "Contacts must be in every selected campaign. Pick one to filter by lead status or engagement.",
                                items: merged(campaigns.map { ($0.id, $0.name ?? "Untitled campaign") }, chosen: draft.campaignIDs, placeholder: "Campaign no longer listed"),
                                selection: $draft.campaignIDs
                            )
                        }
                    }
                }
                item { rangeRow("In at least", value: $draft.minCampaigns) }
                item { rangeRow("In at most", value: $draft.maxCampaigns) }

                if leadCampaign != nil {
                    eyebrow("In this campaign")
                    if offersLeadStatus {
                        item {
                            menuRow(
                                "Lead status",
                                value: draft.leadStatus.map(ContactLeadCriteria.statusLabel) ?? "Any",
                                options: [("Any", draft.leadStatus == nil)] + ContactLeadCriteria.statuses.map { ($0.label, draft.leadStatus == $0.id) }
                            ) { picked in
                                draft.leadStatus = ContactLeadCriteria.statuses.first { $0.label == picked }?.id
                            }
                        }
                    }
                    item {
                        menuRow(
                            "Engagement",
                            value: draft.engagement.map(ContactLeadCriteria.engagementLabel) ?? "Any",
                            options: [("Any", draft.engagement == nil)] + ContactLeadCriteria.engagements.map { ($0.label, draft.engagement == $0.id) }
                        ) { picked in
                            draft.engagement = ContactLeadCriteria.engagements.first { $0.label == picked }?.id
                        }
                    }
                    note("Not opened, not clicked and not replied only count leads that were sent at least one email.")
                }

                eyebrow("Dates")
                item { dateRow("Added from", value: $draft.createdAfter) }
                item { dateRow("Added before", value: $draft.createdBefore) }
                item { dateRow("Updated from", value: $draft.updatedAfter) }
                item { dateRow("Updated before", value: $draft.updatedBefore) }
                if let problem = draft.rangeProblem {
                    note(problem, tone: WTheme.negative)
                }

                eyebrow("Custom fields")
                ForEach($draft.customFields) { $field in
                    customFieldRow($field)
                        .listRowInsets(EdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 16))
                        .listRowBackground(WTheme.canvas)
                }
                .onDelete { draft.customFields.remove(atOffsets: $0) }
                item {
                    Button {
                        withAnimation(.snappy) { draft.customFields.append(ContactFieldFilter()) }
                    } label: {
                        Label("Add custom field", systemImage: "plus")
                            .font(.system(size: 13.5, weight: .medium))
                    }
                    .buttonStyle(OutlineButtonStyle(size: .small))
                }
                Text("Match by any custom property, like a job title or plan.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.inkTertiary)
                    .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 24, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(WTheme.canvas)
            }
            .listStyle(.plain)
            .listRowSeparatorTint(WTheme.hairline)
            .scrollContentBackground(.hidden)
            .background(WTheme.canvas)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: draft.campaignIDs) {
                // Lead criteria lose their campaign when the choice is no longer exactly one.
                if leadCampaign == nil {
                    draft.leadStatus = nil
                    draft.engagement = nil
                }
            }
            .navigationTitle("Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Apply") { onApply(draft.normalized(fixedCampaign: fixedCampaign)); dismiss() }
                        .fontWeight(.semibold)
                        .disabled(draft.rangeProblem != nil)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive) {
                        // The sort is the member's saved view, so a reset clears only the criteria.
                        withAnimation(.snappy) { draft = draft.clearingCriteria() }
                    } label: {
                        Label("Clear filters", systemImage: "arrow.counterclockwise")
                    }
                    .disabled(draft.activeCount == 0)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var subLabel: String {
        switch draft.subscribed {
        case .some(true): "Subscribed"
        case .some(false): "Unsubscribed"
        case nil: "Any"
        }
    }

    /// "Any", one name, or "Gmail and 2 more".
    private func summarize(_ ids: Set<String>, _ name: (String) -> String) -> String {
        let names = ids.map(name).sorted()
        switch names.count {
        case 0: return "Any"
        case 1: return names[0]
        default: return "\(names[0]) +\(names.count - 1)"
        }
    }

    /// Listed options plus any chosen id the list no longer carries, so it stays visible and removable.
    private func merged(_ items: [(String, String)], chosen: Set<String>, placeholder: String) -> [(String, String)] {
        let listed = Set(items.map(\.0))
        return items + chosen.subtracting(listed).sorted().map { ($0, placeholder) }
    }

    private func pickRow<Destination: View>(_ label: String, summary: String, @ViewBuilder destination: () -> Destination) -> some View {
        let target = destination()
        return NavigationLink {
            target
        } label: {
            HStack {
                Text(label).font(.system(size: 15)).foregroundStyle(WTheme.ink)
                Spacer(minLength: 8)
                Text(summary)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(summary == "Any" ? WTheme.inkTertiary : WTheme.ink)
                    .lineLimit(1)
            }
            .frame(minHeight: 34)
        }
    }

    private func note(_ text: String, tone: Color = WTheme.inkTertiary) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(tone)
            .fixedSize(horizontal: false, vertical: true)
            .listRowInsets(EdgeInsets(top: 2, leading: 20, bottom: 8, trailing: 20))
            .listRowSeparator(.hidden)
            .listRowBackground(WTheme.canvas)
    }

    // MARK: List primitives

    private func eyebrow(_ title: String) -> some View {
        EyebrowLabel(title)
            .listRowInsets(EdgeInsets(top: 22, leading: 20, bottom: 6, trailing: 20))
            .listRowSeparator(.hidden)
            .listRowBackground(WTheme.canvas)
    }

    private func item<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets(top: 6, leading: 20, bottom: 6, trailing: 20))
            .listRowBackground(WTheme.canvas)
    }

    // MARK: Rows

    /// A row whose value is a native dropdown menu (label + value + chevrons).
    private func menuRow(_ label: String, value: String, options: [(String, Bool)], onPick: @escaping (String) -> Void) -> some View {
        HStack {
            Text(label).font(.system(size: 15)).foregroundStyle(WTheme.ink)
            Spacer(minLength: 8)
            Menu {
                ForEach(options, id: \.0) { title, selected in
                    Button { onPick(title) } label: {
                        if selected { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                }
            } label: {
                FilterValueChip(text: value)
            }
        }
        .frame(minHeight: 34)
    }

    /// Category multi-select as a dropdown of checkable items.
    private var categoriesRow: some View {
        HStack {
            Text("Categories").font(.system(size: 15)).foregroundStyle(WTheme.ink)
            Spacer(minLength: 8)
            Menu {
                if !draft.categoryIDs.isEmpty {
                    Button(role: .destructive) { draft.categoryIDs.removeAll() } label: { Label("Clear", systemImage: "xmark") }
                }
                ForEach(categories) { category in
                    Button {
                        if draft.categoryIDs.contains(category.id) { draft.categoryIDs.remove(category.id) }
                        else { draft.categoryIDs.insert(category.id) }
                    } label: {
                        if draft.categoryIDs.contains(category.id) {
                            Label(category.title ?? "Untitled", systemImage: "checkmark")
                        } else {
                            Text(category.title ?? "Untitled")
                        }
                    }
                }
            } label: {
                FilterValueChip(text: draft.categoryIDs.isEmpty ? "All" : "\(draft.categoryIDs.count) selected")
            }
        }
        .frame(minHeight: 34)
    }

    private func rangeRow(_ label: String, value: Binding<Int?>) -> some View {
        let enabled = value.wrappedValue != nil
        return HStack(spacing: 12) {
            Text(label).font(.system(size: 15)).foregroundStyle(enabled ? WTheme.ink : WTheme.inkSecondary)
            Spacer(minLength: 8)
            if enabled {
                MiniStepper(value: Binding(get: { value.wrappedValue ?? 0 }, set: { value.wrappedValue = $0 }), range: 0 ... 100)
                    .transition(.scale.combined(with: .opacity))
                Text("campaign\((value.wrappedValue ?? 0) == 1 ? "" : "s")").font(WFont.meta(11)).foregroundStyle(WTheme.inkTertiary)
            }
            Toggle("", isOn: Binding(
                get: { enabled },
                set: { on in withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { value.wrappedValue = on ? (value.wrappedValue ?? 1) : nil } }
            ))
            .labelsHidden()
        }
        .frame(minHeight: 34)
    }

    private func dateRow(_ label: String, value: Binding<Date?>) -> some View {
        let enabled = value.wrappedValue != nil
        return HStack(spacing: 12) {
            Text(label).font(.system(size: 15)).foregroundStyle(enabled ? WTheme.ink : WTheme.inkSecondary)
            Spacer(minLength: 8)
            if enabled {
                DatePicker("", selection: Binding(get: { value.wrappedValue ?? Date() }, set: { value.wrappedValue = $0 }), displayedComponents: .date)
                    .labelsHidden()
                    .transition(.opacity)
            }
            Toggle("", isOn: Binding(
                get: { enabled },
                set: { on in withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) { value.wrappedValue = on ? (value.wrappedValue ?? Date()) : nil } }
            ))
            .labelsHidden()
        }
        .frame(minHeight: 34)
    }

    /// A clean two-line custom-field row: name + match-type dropdown on top,
    /// a plain value field below. Swipe the row to delete it.
    private func customFieldRow(_ field: Binding<ContactFieldFilter>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                TextField("Field name", text: field.name)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                Menu {
                    ForEach(ContactFilterType.allCases, id: \.self) { type in
                        Button { field.wrappedValue.type = type } label: {
                            if field.wrappedValue.type == type { Label(type.label, systemImage: "checkmark") } else { Text(type.label) }
                        }
                    }
                } label: {
                    FilterValueChip(text: field.wrappedValue.type.label)
                }
            }
            TextField("Value to match", text: field.value)
                .font(.system(size: 14))
                .foregroundStyle(WTheme.inkSecondary)
        }
    }
}

/// Hairline value chip with up/down chevrons, the label of a dropdown menu.
private struct FilterValueChip: View {
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .contentTransition(.numericText())
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(WTheme.inkTertiary)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(WTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }
}

/// Two round hairline steppers around a monospaced value.
private struct MiniStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>

    var body: some View {
        HStack(spacing: 8) {
            button("minus") { if value > range.lowerBound { value -= 1 } }
            Text("\(value)")
                .font(WFont.meta(14, weight: .medium))
                .foregroundStyle(WTheme.ink)
                .monospacedDigit()
                .frame(minWidth: 22)
                .contentTransition(.numericText())
            button("plus") { if value < range.upperBound { value += 1 } }
        }
    }

    private func button(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.snappy) { action() }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(WTheme.ink)
                .frame(width: 28, height: 28)
                .background(WTheme.raised, in: Circle())
                .overlay(Circle().strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
        }
        .buttonStyle(TapScaleStyle())
    }
}

/// A searchable checklist pushed from the filter sheet; long lists (campaigns, providers) stay usable on a phone.
struct ContactMultiPickList: View {
    let title: String
    let footer: String
    let items: [(String, String)]
    @Binding var selection: Set<String>
    @State private var search = ""

    private var shown: [(String, String)] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        return items.filter { $0.1.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        List {
            Section {
                ForEach(shown, id: \.0) { id, label in
                    Button {
                        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
                    } label: {
                        HStack {
                            Text(label).foregroundStyle(WTheme.ink)
                            Spacer(minLength: 8)
                            if selection.contains(id) {
                                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(WTheme.accent)
                            }
                        }
                        .frame(minHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection.contains(id) ? .isSelected : [])
                }
            } footer: {
                Text(footer)
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .automatic))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !selection.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear") { selection.removeAll() }
                }
            }
        }
    }
}

import SwiftUI

private extension View {
    /// The hairline card the connect flow's file review uses.
    func importCard() -> some View {
        padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WTheme.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(WTheme.hairlineStrong, lineWidth: 1))
    }
}

private func plural(_ n: Int, _ one: String, _ many: String) -> String {
    "\(n.formatted()) \(n == 1 ? one : many)"
}

// MARK: - Columns editor

/// Edits what each column holds. Changes stay here until Apply, which re-reads the list.
struct MailboxImportColumnsSheet: View {
    let draft: MailboxFileImportDraft
    let onApply: ([String: String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var mapping: [String: String] = [:]
    @State private var moved: [Int: String] = [:]
    @State private var loaded = false

    private var columns: [MailboxImportPreview.Column] { draft.preview?.columns ?? [] }
    private var dirty: Bool { loaded && mapping != draft.mapping }
    private var hasEmail: Bool { mapping.values.contains("email") }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(columns) { column in
                        row(column)
                    }
                } header: {
                    Text(draft.hasHeader ? "The first row names the columns" : "The file has no header row")
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle("Columns")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        onApply(mapping)
                        dismiss()
                    }
                    .disabled(!dirty || !hasEmail)
                }
            }
        }
        .interactiveDismissDisabled(dirty)
        .onAppear {
            guard !loaded else { return }
            mapping = draft.mapping
            loaded = true
        }
    }

    private var footer: String {
        if !hasEmail { return "Choose which column holds the email addresses." }
        if !mapping.values.contains(where: { MailboxImportField.secrets.contains($0) }) {
            return "No column holds a password. After applying, you can enter one password for every mailbox."
        }
        return "Each field takes one column; choosing it again moves it here. Values of password columns are never shown."
    }

    private func secret(_ column: MailboxImportPreview.Column) -> Bool {
        draft.isSecret(column) || MailboxImportField.secrets.contains(mapping[String(column.index)] ?? "")
    }

    private func row(_ column: MailboxImportPreview.Column) -> some View {
        let key = String(column.index)
        let hidden = secret(column)
        let label = hidden ? MailboxImportPrivacy.columnName(column.index) : draft.columnLabel(column)
        let samples = hidden ? "Values hidden" : (draft.sampleText(column) ?? "Empty")
        let tag = mapping[key] == column.field && mapping[key] != MailboxImportField.ignore
            ? MailboxImportField.sourceLabel(column.source, vendor: draft.preview?.vendor?.label) : nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: hidden ? "key.fill" : "tablecells")
                    .font(.system(size: 12))
                    .foregroundStyle(WTheme.inkTertiary)
                Text(label)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                if let tag { StatusPill(text: tag, tone: column.source == "saved" ? .emerald : .sky) }
            }
            Text(samples)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(WTheme.inkTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            Picker(selection: Binding(get: { mapping[key] ?? MailboxImportField.ignore }, set: { set($0, at: column.index) })) {
                ForEach(MailboxImportField.groups) { group in
                    Section(group.title) {
                        ForEach(group.fields) { field in
                            Text(field.label).tag(field.id)
                        }
                    }
                }
            } label: {
                Text("Holds")
            }
            .pickerStyle(.menu)
            .tint(WTheme.ink)
            if let note = moved[column.index] {
                Text(note)
                    .font(.system(size: 12.5))
                    .foregroundStyle(WTheme.warning)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    /// A one-column field leaves the column that held it, which then says where it went.
    private func set(_ field: String, at index: Int) {
        var next = mapping
        var notes = moved
        notes[index] = nil
        let isRepeatable = MailboxImportField.all.first { $0.id == field }?.repeatable ?? false
        if !isRepeatable {
            for (key, value) in mapping where value == field && key != String(index) {
                next[key] = MailboxImportField.ignore
                if let other = Int(key) {
                    notes[other] = "\(MailboxImportField.title(for: field)) moved to \(MailboxImportPrivacy.columnName(index))."
                }
            }
        }
        next[String(index)] = field
        mapping = next
        moved = notes
    }
}

// MARK: - Review cards

/// The columns as read, the header switch and whether the mapping is remembered.
struct MailboxImportColumnsCard: View {
    let draft: MailboxFileImportDraft
    let onEdit: () -> Void

    private struct Mapped: Identifiable {
        let column: MailboxImportPreview.Column
        let field: String
        var id: Int { column.index }
    }

    private var mapped: [Mapped] {
        (draft.preview?.columns ?? []).compactMap { column in
            let field = draft.mapping[String(column.index)] ?? MailboxImportField.ignore
            return field == MailboxImportField.ignore ? nil : Mapped(column: column, field: field)
        }
    }

    private var origin: String {
        guard let preview = draft.preview else { return "" }
        if draft.mappingTouched { return "Columns as you chose them." }
        if let vendor = preview.vendor { return "Read as a \(vendor.label) export." }
        if preview.savedMapping == true { return "These headers were mapped before, so that mapping is used again." }
        return "Suggested from the headers and values. Check them before importing."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Columns")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(WTheme.ink)
                Spacer()
                Button("Edit columns", action: onEdit)
                    .font(.system(size: 14, weight: .medium))
                    .buttonStyle(.borderless)
                    .frame(minHeight: 44)
                    .disabled(draft.preview?.columns?.isEmpty ?? true)
            }
            Text(origin)
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(mapped.prefix(8)) { item in
                    mappedRow(item.column, item.field)
                }
                if mapped.count > 8 {
                    Text("and \(plural(mapped.count - 8, "more column", "more columns"))")
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.inkTertiary)
                }
                if mapped.isEmpty {
                    Text("No column is imported yet.")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.negative)
                }
            }
            Toggle("First row is a header", isOn: Binding(get: { draft.hasHeader }, set: { draft.setHeader($0) }))
                .font(.system(size: 14))
                .tint(WTheme.ink)
                .frame(minHeight: 44)
            if draft.hasHeader {
                Toggle("Remember these columns for files with the same headers", isOn: Binding(get: { draft.saveMapping }, set: { draft.saveMapping = $0 }))
                    .font(.system(size: 14))
                    .tint(WTheme.ink)
                    .frame(minHeight: 44)
            }
        }
        .importCard()
    }

    private func mappedRow(_ column: MailboxImportPreview.Column, _ field: String) -> some View {
        HStack(spacing: 8) {
            Text(MailboxImportField.title(for: field))
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(WTheme.ink)
            Image(systemName: "arrow.left")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(WTheme.inkTertiary)
            Text(draft.columnLabel(column))
                .font(.system(size: 13.5))
                .foregroundStyle(WTheme.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if draft.isSecret(column) {
                Image(systemName: "key.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(WTheme.inkTertiary)
                    .accessibilityLabel("Values hidden")
            }
        }
    }
}

/// Update or skip mailboxes already connected, with what each choice does to them.
struct MailboxImportExistingCard: View {
    let draft: MailboxFileImportDraft

    var body: some View {
        let count = draft.existingCount
        VStack(alignment: .leading, spacing: 10) {
            Text("\(plural(count, "mailbox is", "mailboxes are")) already connected")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(WTheme.ink)
            Picker("Already connected", selection: Binding(get: { draft.existing }, set: { draft.existing = $0 })) {
                Text("Update").tag(MailboxImportExisting.update)
                Text("Skip").tag(MailboxImportExisting.skip)
            }
            .pickerStyle(.segmented)
            Text(draft.existing == .update
                 ? "Each one's stored password, servers and sign-in are replaced by its row, and the row's settings and the warmup choice below apply to it."
                 : "Each one stays exactly as it is: its password, servers, settings and warmup are not touched.")
                .font(.system(size: 13))
                .foregroundStyle(WTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .importCard()
        .animation(.snappy, value: draft.existing)
    }
}

/// Grouped problems with their fix and the lines they apply to.
struct MailboxImportIssuesCard: View {
    let issues: [MailboxImportPreview.Issue]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(issues, id: \.cause) { issue in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(WTheme.warning)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(issue.title) (\(plural(issue.count, "row", "rows")))")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(WTheme.ink)
                        Text(MailboxImportPrivacy.problem(issue.fix))
                            .font(.system(size: 13))
                            .foregroundStyle(WTheme.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let lines = linesText(issue) {
                            Text(lines)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(WTheme.inkTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tone.amber.background, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func linesText(_ issue: MailboxImportPreview.Issue) -> String? {
        guard let lines = issue.lines, !lines.isEmpty else { return nil }
        let shown = lines.prefix(8).map(String.init).joined(separator: ", ")
        let more = issue.count - min(lines.count, 8)
        return more > 0 ? "Lines \(shown) and \(more.formatted()) more" : "Line\(lines.count == 1 ? "" : "s") \(shown)"
    }
}

/// The first rows as each would land, with the reason a row can't.
struct MailboxImportRowsCard: View {
    let draft: MailboxFileImportDraft
    @State private var shown = 8

    private var rows: [MailboxImportPreview.Row] { draft.preview?.rows ?? [] }

    var body: some View {
        let total = draft.preview?.summary.total ?? rows.count
        let visible = Array(rows.prefix(shown))
        VStack(alignment: .leading, spacing: 0) {
            Text(total > rows.count ? "First \(rows.count.formatted()) of \(plural(total, "row", "rows"))" : plural(total, "row", "rows"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WTheme.inkTertiary)
                .padding(.bottom, 8)
            ForEach(visible) { row in
                rowView(row)
                if row.id != visible.last?.id {
                    Rectangle().fill(WTheme.hairline).frame(height: 1)
                }
            }
            if rows.count > shown {
                Button("Show \(min(20, rows.count - shown)) more") { withAnimation(.snappy) { shown += 20 } }
                    .font(.system(size: 14, weight: .medium))
                    .buttonStyle(.borderless)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .importCard()
    }

    private func rowView(_ row: MailboxImportPreview.Row) -> some View {
        let state = status(row)
        let address = draft.emailColumnRisky ? nil : row.email.flatMap { $0.isEmpty ? nil : $0 }
        return HStack(alignment: .top, spacing: 10) {
            Text("\(row.line)")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(WTheme.inkTertiary)
                .frame(width: 34, alignment: .leading)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(address ?? (draft.emailColumnRisky ? "Address hidden" : "No address"))
                    .font(.system(size: 14))
                    .foregroundStyle(address == nil ? WTheme.inkTertiary : WTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let problem = row.problem, !problem.isEmpty {
                    Text(MailboxImportPrivacy.problem(problem))
                        .font(.system(size: 12.5))
                        .foregroundStyle(WTheme.negative)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            StatusPill(text: state.text, tone: state.tone)
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private func status(_ row: MailboxImportPreview.Row) -> (text: String, tone: Tone) {
        switch row.status {
        case "ready": ("Ready", .emerald)
        case "needs_signin": ("Needs sign-in", .sky)
        case "existing": draft.existing == .update ? ("Updates", .slate) : ("Skipped", .slate)
        case "duplicate": ("Duplicate", .slate)
        default: ("Can't import", .rose)
        }
    }
}

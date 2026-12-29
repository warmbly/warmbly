import SwiftUI

/// What a stored whole number reads as; an unreadable or out-of-range value is shown, never replaced.
enum PreciseIntegerState: Equatable, Sendable {
    case unset
    case whole(Int)
    /// A saved value that is not a whole number Swift can hold, kept as the text it arrived as.
    case unreadable(String)

    init(_ value: Int?) {
        self = value.map(Self.whole) ?? .unset
    }

    init(_ value: WorkspaceValue?) {
        switch value {
        case nil, .null?: self = .unset
        case .number(let n)?: self = PreciseInteger.exact(n).map(Self.whole) ?? .unreadable(n.description)
        case .string(let s)? where s.isEmpty: self = .unset
        case .some(let other): self = .unreadable(other.text)
        }
    }

    var value: Int? {
        if case .whole(let n) = self { return n }
        return nil
    }
}

/// A labelled shortcut in the editor, such as "Any" for zero.
struct PreciseIntegerShortcut: Hashable, Sendable {
    let label: String
    let value: Int
}

enum PreciseInteger {
    /// The exact Int a decimal holds, or nil when it is fractional, not a number, or beyond Int.
    static func exact(_ n: Decimal) -> Int? {
        guard !n.isNaN else { return nil }
        var source = n
        var rounded = Decimal()
        NSDecimalRound(&rounded, &source, 0, .plain)
        guard rounded == n else { return nil }
        var digits = rounded.description
        if digits.contains(".") {
            while digits.hasSuffix("0") { digits.removeLast() }
            if digits.hasSuffix(".") { digits.removeLast() }
        }
        return Int(digits)
    }

    enum Parsed: Equatable {
        case empty
        case value(Int)
        case invalid(String)
    }

    /// Reads typed text exactly: optional minus, ASCII digits only, nothing rounded or clamped.
    static func parse(_ text: String, range: ClosedRange<Int>, unit: String) -> Parsed {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        guard isDigits(trimmed) else {
            return .invalid("Use digits only, with no spaces, commas or decimals.")
        }
        guard let n = Int(trimmed) else {
            return .invalid(trimmed.hasPrefix("-") ? "That number is too small to store." : "That number is too large to store.")
        }
        guard range.contains(n) else { return .invalid("Choose \(span(range, unit: unit)).") }
        return .value(n)
    }

    /// Optional minus then ASCII digits, the only shape typed text may take.
    static func isDigits(_ trimmed: String) -> Bool {
        let body = trimmed.hasPrefix("-") ? trimmed.dropFirst() : Substring(trimmed)
        return !body.isEmpty && body.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// How far n sits outside range, exact at both Int extremes; zero when inside.
    static func gap(_ n: Int, from range: ClosedRange<Int>) -> UInt {
        if n < range.lowerBound { return UInt(bitPattern: range.lowerBound &- n) }
        if n > range.upperBound { return UInt(bitPattern: n &- range.upperBound) }
        return 0
    }

    /// Positive steps in their given order, each once; zero, negative and repeated entries are dropped.
    static func usable(_ steps: [Int]) -> [Int] {
        var seen = Set<Int>()
        return steps.filter { $0 > 0 && seen.insert($0).inserted }
    }

    /// "1 to 90 days", or "1 or more contacts" when there is no upper limit.
    static func span(_ range: ClosedRange<Int>, unit: String) -> String {
        let u = unit.isEmpty ? "" : " \(unit)"
        if range.upperBound == Int.max { return "\(range.lowerBound.formatted())\(u) or more" }
        return "\(range.lowerBound.formatted()) to \(range.upperBound.formatted())\(u)"
    }

    /// Exact seconds with a readable breakdown, so 91 never reads as one minute.
    static func duration(_ seconds: Int) -> String {
        guard seconds >= 60 else { return "\(seconds) s" }
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        let parts = [h > 0 ? "\(h) h" : nil, m > 0 ? "\(m) min" : nil, s > 0 ? "\(s) s" : nil].compactMap { $0 }
        return "\(seconds.formatted()) s (\(parts.joined(separator: " ")))"
    }
}

/// An exact whole number edited in a sheet; Done commits only valid values, and saved out-of-range values show as-is.
struct PreciseIntegerField: View {
    let title: String
    let state: PreciseIntegerState
    let range: ClosedRange<Int>
    let unit: String
    /// How a value reads in the row and under the field; defaults to the grouped number and unit.
    let format: ((Int) -> String)?
    let unsetLabel: String
    let steps: [Int]
    let shortcuts: [PreciseIntegerShortcut]
    let note: String?
    /// An extra rule beyond the range, such as low not above high; returns the explanation when it fails.
    let check: ((Int) -> String?)?
    /// Whether Done on an empty field commits nil (clears the value).
    let allowsUnset: Bool
    let disabled: Bool
    let commit: (Int?) -> Void

    @State private var editing = false

    init(title: String, state: PreciseIntegerState, range: ClosedRange<Int>, unit: String = "",
         format: ((Int) -> String)? = nil, unsetLabel: String = "Not set", steps: [Int] = [1, 10],
         shortcuts: [PreciseIntegerShortcut] = [], note: String? = nil, check: ((Int) -> String?)? = nil,
         allowsUnset: Bool = false, disabled: Bool = false, commit: @escaping (Int?) -> Void) {
        self.title = title
        self.state = state
        self.range = range
        self.unit = unit
        self.format = format
        self.unsetLabel = unsetLabel
        self.steps = steps
        self.shortcuts = shortcuts
        self.note = note
        self.check = check
        self.allowsUnset = allowsUnset
        self.disabled = disabled
        self.commit = commit
    }

    private func show(_ n: Int) -> String {
        if let format { return format(n) }
        return unit.isEmpty ? n.formatted() : "\(n.formatted()) \(unit)"
    }

    private var display: String {
        switch state {
        case .unset: unsetLabel
        case .whole(let n): show(n)
        case .unreadable(let raw): raw.isEmpty ? "Unreadable" : raw
        }
    }

    private var problem: String? {
        switch state {
        case .unset: return nil
        case .unreadable: return "Saved value is not a whole number."
        case .whole(let n):
            if !range.contains(n) { return "Saved value is outside \(PreciseInteger.span(range, unit: unit))." }
            return check?(n)
        }
    }

    var body: some View {
        Button { editing = true } label: {
            HStack(spacing: 8) {
                Text(title).foregroundStyle(.primary)
                Spacer(minLength: 8)
                if problem != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WTheme.negative).accessibilityHidden(true)
                }
                Text(display)
                    .monospacedDigit()
                    .foregroundStyle(problem == nil ? Color.secondary : WTheme.negative)
                    .multilineTextAlignment(.trailing)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(problem.map { "\(display). \($0)" } ?? display)
        .accessibilityHint(disabled ? "" : "Opens an editor")
        .accessibilityAddTraits(.isButton)
        .sheet(isPresented: $editing) {
            PreciseIntegerEditor(field: self, initial: initialText) { commit($0) }
        }
    }

    private var initialText: String {
        switch state {
        case .unset: ""
        case .whole(let n): String(n)
        case .unreadable(let raw): raw
        }
    }

    fileprivate func label(_ n: Int) -> String { show(n) }
}

private struct PreciseIntegerEditor: View {
    let field: PreciseIntegerField
    let apply: (Int?) -> Void
    @State private var text: String
    /// Set once Done, Return or Cancel has run, so a second arrival writes nothing.
    @State private var finished = false
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(field: PreciseIntegerField, initial: String, apply: @escaping (Int?) -> Void) {
        self.field = field
        self.apply = apply
        _text = State(initialValue: initial)
    }

    private var parsed: PreciseInteger.Parsed {
        PreciseInteger.parse(text, range: field.range, unit: field.unit)
    }

    /// The value Done would commit, or the reason it cannot.
    private var outcome: Result<Int?, WorkspaceIssue> {
        switch parsed {
        case .empty:
            return field.allowsUnset ? .success(nil) : .failure(WorkspaceIssue("Enter a whole number."))
        case .invalid(let why):
            return .failure(WorkspaceIssue(why))
        case .value(let n):
            if let why = field.check?(n) { return .failure(WorkspaceIssue(why)) }
            return .success(n)
        }
    }

    private var steps: [Int] { PreciseInteger.usable(field.steps) }

    /// Where stepping starts: the typed whole number, the default only for an empty field, nil for unreadable text.
    private var base: Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return field.range.contains(0) ? 0 : field.range.lowerBound }
        guard PreciseInteger.isDigits(trimmed) else { return nil }
        return Int(trimmed)
    }

    private var canCommit: Bool {
        guard !finished, !field.disabled else { return false }
        if case .success = outcome { return true }
        return false
    }

    private func done() {
        guard canCommit, case .success(let value) = outcome else { return }
        finished = true
        apply(value)
        dismiss()
    }

    private func cancel() {
        finished = true
        dismiss()
    }

    /// The stepped value, or nil when it would overflow or move further from the allowed range.
    private func stepped(_ delta: Int) -> Int? {
        guard !finished, !field.disabled, let base else { return nil }
        let (next, overflow) = base.addingReportingOverflow(delta)
        guard !overflow else { return nil }
        let range = field.range
        if range.contains(next) { return next }
        if range.contains(base) { return nil }
        // Out of range: only a step that stays on the same side and comes closer is offered.
        guard (base < range.lowerBound) == (next < range.lowerBound) else { return nil }
        return PreciseInteger.gap(next, from: range) < PreciseInteger.gap(base, from: range) ? next : nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        TextField(field.unsetLabel, text: $text)
                            .keyboardType(field.range.lowerBound < 0 ? .numbersAndPunctuation : .numberPad)
                            .font(.title2.monospacedDigit())
                            .focused($focused)
                            .disabled(field.disabled)
                            .submitLabel(.done)
                            .onSubmit(done)
                            .onKeyPress(.upArrow) { steps.first.map { step($0) } ?? .ignored }
                            .onKeyPress(.downArrow) { steps.first.map { step(-$0) } ?? .ignored }
                            .accessibilityLabel(field.unit.isEmpty ? field.title : "\(field.title) in \(field.unit)")
                        if !field.unit.isEmpty { Text(field.unit).foregroundStyle(.secondary) }
                    }
                    .frame(minHeight: 44)
                    if case .value(let n) = parsed, field.format != nil {
                        Text(field.label(n)).font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    if field.disabled {
                        Label("You can no longer change this value. Nothing was saved.", systemImage: "lock")
                    } else {
                        footer
                    }
                }

                if !steps.isEmpty {
                    Section("Adjust") {
                        ForEach(steps, id: \.self) { step in
                            HStack(spacing: 12) {
                                stepButton(-step)
                                stepButton(step)
                            }
                        }
                    }
                }

                if !field.shortcuts.isEmpty {
                    Section {
                        ForEach(field.shortcuts, id: \.self) { shortcut in
                            Button {
                                text = String(shortcut.value)
                            } label: {
                                LabeledContent(shortcut.label, value: field.label(shortcut.value))
                                    .frame(minHeight: 44)
                            }
                            .disabled(field.disabled || !field.range.contains(shortcut.value))
                        }
                    }
                }

                if let note = field.note {
                    Section { Text(note).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle(field.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: done)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canCommit)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private var footer: some View {
        switch outcome {
        case .failure(let issue):
            Label(issue.message, systemImage: "exclamationmark.circle")
                .foregroundStyle(WTheme.negative)
        case .success(.none):
            Text("Done clears the value.")
        case .success:
            Text("Allowed: \(PreciseInteger.span(field.range, unit: field.unit)).")
        }
    }

    private func step(_ delta: Int) -> KeyPress.Result {
        guard let next = stepped(delta) else { return .ignored }
        text = String(next)
        return .handled
    }

    private func stepButton(_ delta: Int) -> some View {
        let next = stepped(delta)
        let magnitude = delta.magnitude.formatted()
        return Button {
            if let next = stepped(delta) { text = String(next) }
        } label: {
            Label(delta < 0 ? "− \(magnitude)" : "+ \(magnitude)", systemImage: delta < 0 ? "minus" : "plus")
                .labelStyle(.titleOnly)
                .monospacedDigit()
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(next == nil)
        .accessibilityLabel(delta < 0 ? "Decrease by \(magnitude)" : "Increase by \(magnitude)")
    }
}

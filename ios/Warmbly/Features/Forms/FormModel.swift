import SwiftUI
import UIKit

/// Every block a form can hold. Mirrors `models.FormFieldType` and the web palette.
enum FormBlockKind: String, CaseIterable, Identifiable {
    case text, email, phone, textarea, number, select, radio, checkboxes, checkbox, date, hidden
    case heading, paragraph, divider
    case pageBreak = "page_break"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .text: "Text"
        case .email: "Email"
        case .phone: "Phone"
        case .textarea: "Long text"
        case .number: "Number"
        case .select: "Dropdown"
        case .radio: "Radio buttons"
        case .checkboxes: "Checkbox group"
        case .checkbox: "Single checkbox"
        case .date: "Date"
        case .hidden: "Hidden field"
        case .heading: "Heading"
        case .paragraph: "Text block"
        case .divider: "Divider"
        case .pageBreak: "Page break"
        }
    }

    var symbol: String {
        switch self {
        case .text: "textformat"
        case .email: "at"
        case .phone: "phone"
        case .textarea: "text.alignleft"
        case .number: "number"
        case .select: "chevron.up.chevron.down"
        case .radio: "smallcircle.filled.circle"
        case .checkboxes: "checklist"
        case .checkbox: "checkmark.square"
        case .date: "calendar"
        case .hidden: "eye.slash"
        case .heading: "textformat.size.larger"
        case .paragraph: "text.justify.left"
        case .divider: "minus"
        case .pageBreak: "rectangle.split.1x2"
        }
    }

    /// Collects a value on submit.
    var isInput: Bool { ![.heading, .paragraph, .divider, .pageBreak].contains(self) }
    var hasOptions: Bool { self == .select || self == .radio || self == .checkboxes }
    /// Shown to visitors as a question with a label.
    var isVisibleInput: Bool { isInput && self != .hidden }
    var isLayout: Bool { !isInput }

    static let fields: [Self] = allCases.filter(\.isInput)
    static let layout: [Self] = allCases.filter(\.isLayout)

    init(field: WorkspaceDocument) { self = Self(rawValue: field.text("type")) ?? .text }

    var defaultLabel: String {
        switch self {
        case .textarea: "Message"
        case .select, .radio: "Pick one"
        case .checkboxes: "Pick any"
        case .checkbox: "Checkbox"
        case .paragraph, .divider, .pageBreak: ""
        default: label
        }
    }
}

/// Field limits enforced by `models.ValidateFormFields`; lengths are UTF-8 bytes, as Go counts them.
enum FormLimits {
    static let maxFields = 60
    static let maxName = 120
    static let maxLabel = 200
    static let maxText = 2000
    static let maxOptions = 50
    static let maxOption = 100
    static let maxDomains = 20
    static let radius = 0...24
    static let width = 320...960
    static let logoBytes = 1024 * 1024
    static let imageBytes = 4 * 1024 * 1024
    static let logoPixels = 1024
    static let imagePixels = 2560
}

enum FormCatalog {
    static let contactColumns: [(String, String)] = [
        ("", "Custom field (by label)"), ("first_name", "First name"), ("last_name", "Last name"),
        ("email", "Email"), ("company", "Company"), ("phone", "Phone")
    ]

    /// A slug matching `^[a-z0-9][a-z0-9_-]{0,39}$`, unique within the form.
    static func newID(_ kind: FormBlockKind, taken: Set<String>) -> String {
        let prefix = kind.rawValue.filter { $0.isLetter || $0.isNumber }
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        while true {
            let suffix = String((0..<8).map { _ in alphabet.randomElement()! })
            let id = "\(prefix)-\(suffix)"
            if !taken.contains(id) { return id }
        }
    }

    static func newField(_ kind: FormBlockKind, taken: Set<String>) -> WorkspaceDocument {
        var field: WorkspaceDocument = [
            "id": .string(newID(kind, taken: taken)), "type": .string(kind.rawValue),
            "label": .string(kind.defaultLabel), "required": .bool(false)
        ]
        if kind.hasOptions { field["options"] = .strings(["Option 1", "Option 2"]) }
        switch kind {
        case .email: field["map_to"] = .string("email")
        case .paragraph: field["value"] = .string("Write something…")
        case .checkbox: field["placeholder"] = .string("I agree")
        case .textarea: field["rows"] = .integer(4)
        default: break
        }
        return field
    }

    /// A copy with a fresh id that never takes the original's contact column.
    static func duplicate(_ field: WorkspaceDocument, taken: Set<String>) -> WorkspaceDocument {
        var copy = field
        let kind = FormBlockKind(field: field)
        copy["id"] = .string(newID(kind, taken: taken))
        if kind != .email { copy["map_to"] = nil }
        return copy
    }

    /// Clears what a new kind cannot carry and seeds what it needs, keeping everything else.
    static func retype(_ field: WorkspaceDocument, to kind: FormBlockKind, others: [WorkspaceDocument]) -> WorkspaceDocument {
        var next = field
        next["type"] = .string(kind.rawValue)
        if kind.hasOptions {
            if field.strings("options").isEmpty { next["options"] = .strings(["Option 1", "Option 2"]) }
        } else {
            next["options"] = nil
        }
        if !kind.isInput || (kind != .email && field.text("map_to") == "email" && FormBlockKind(field: field) == .email) {
            next["map_to"] = nil
        }
        if kind == .email {
            let emailTaken = others.contains { $0.text("map_to") == "email" || $0.text("type") == "email" }
            next["map_to"] = emailTaken ? nil : .string("email")
        }
        if kind != .textarea { next["rows"] = nil }
        if kind.isLayout { next["required"] = .bool(false); next["width"] = nil }
        if next.text("label").isEmpty, kind.isVisibleInput { next["label"] = .string(kind.defaultLabel) }
        return next
    }
}

// MARK: - Pages

enum FormPaging {
    struct Page {
        var title: String
        var fields: [WorkspaceDocument]
    }

    /// Mirrors `splitPages`: a break titles the page it opens and empty pages are dropped.
    static func pages(_ fields: [WorkspaceDocument]) -> [Page] {
        var pages = [Page(title: "", fields: [])]
        for field in fields {
            if FormBlockKind(field: field) == .pageBreak {
                pages.append(Page(title: field.text("label"), fields: []))
            } else {
                pages[pages.count - 1].fields.append(field)
            }
        }
        let filled = pages.filter { !$0.fields.isEmpty }
        return filled.isEmpty ? [pages[0]] : filled
    }

    /// Mirrors `focusSteps`: each visible input anchors a screen with the blocks written before it.
    static func focusSteps(_ fields: [WorkspaceDocument]) -> [[WorkspaceDocument]] {
        var steps: [[WorkspaceDocument]] = []
        var pending: [WorkspaceDocument] = []
        for field in fields {
            let kind = FormBlockKind(field: field)
            if kind == .pageBreak { continue }
            pending.append(field)
            if kind.isVisibleInput {
                steps.append(pending)
                pending = []
            }
        }
        if !pending.isEmpty {
            if steps.isEmpty { steps.append(pending) } else { steps[steps.count - 1] += pending }
        }
        return steps
    }

    static func screens(_ fields: [WorkspaceDocument], focus: Bool) -> [Page] {
        focus ? focusSteps(fields).map { Page(title: "", fields: $0) } : pages(fields)
    }

    /// The 1-based page each block sits on in the builder, counting every break.
    static func pageNumbers(_ fields: [WorkspaceDocument]) -> [Int] {
        var page = 1
        return fields.map { field in
            if FormBlockKind(field: field) == .pageBreak { page += 1 }
            return page
        }
    }

    /// Groups blocks into visual rows: two adjacent half-width inputs share one.
    static func rows(_ fields: [WorkspaceDocument]) -> [[WorkspaceDocument]] {
        var rows: [[WorkspaceDocument]] = []
        for field in fields {
            let kind = FormBlockKind(field: field)
            let half = field.text("width") == "half" && kind.isInput
            if half, let last = rows.last, last.count == 1, last[0].text("width") == "half",
               FormBlockKind(field: last[0]).isInput {
                rows[rows.count - 1].append(field)
            } else {
                rows.append([field])
            }
        }
        return rows
    }
}

// MARK: - Design

/// The Swift twin of `resolveDesign` in designCore.ts, so the canvas and preview read one truth.
struct FormLook {
    enum Layout: String { case card, wide, split }
    enum HeaderAlign: String { case left, center, between }

    let fontID: String
    let pageBackground: Color
    let pageBackgroundEnd: Color?
    let formBackground: Color
    let text: Color
    let label: Color
    let inputBackground: Color
    let inputBorder: Color
    let inputText: Color
    let placeholder: Color
    let accent: Color
    let buttonBackground: Color
    let buttonText: Color
    let buttonLabel: String
    let buttonPadding: EdgeInsets
    let buttonFontSize: CGFloat
    let buttonFullWidth: Bool
    let radius: CGFloat
    let inputRadius: CGFloat
    let maxWidth: CGFloat
    let gap: CGFloat
    let shadow: Bool
    let layout: Layout
    let focus: Bool
    let centered: Bool
    let showProgress: Bool
    let backgroundSize: String
    let backgroundOverlay: Double
    let headerEnabled: Bool
    let headerTitle: String
    let headerBackground: Color
    let headerInline: Bool
    let headerAlign: HeaderAlign
    let headerSticky: Bool
    let headerShowLogo: Bool
    let coverTitle: String
    let coverSubtitle: String
    let logoHeight: CGFloat
    let logoOnPage: Bool

    init(_ d: WorkspaceDocument) {
        func color(_ key: String, _ fallback: UInt32) -> Color {
            WorkspaceColorPicker.color(d.text(key), fallback: Color(hex: fallback))
        }
        fontID = FormFonts.catalog.contains { $0.id == d.text("font_family") } ? d.text("font_family") : "system"
        let radius = d.int("border_radius", 10)
        self.radius = CGFloat(radius)
        inputRadius = CGFloat(min(radius, 12))
        let size = d.text("button_size", "md")
        let pad: (CGFloat, CGFloat, CGFloat) = size == "sm" ? (8, 16, 13) : size == "lg" ? (13, 26, 16) : (10, 20, 14)
        buttonPadding = EdgeInsets(top: pad.0, leading: pad.1, bottom: pad.0, trailing: pad.1)
        buttonFontSize = pad.2
        pageBackground = color("page_background", 0xF8FAFC)
        pageBackgroundEnd = d.text("page_background_end").isEmpty ? nil : color("page_background_end", 0xF8FAFC)
        formBackground = color("form_background", 0xFFFFFF)
        text = color("text_color", 0x0F172A)
        label = color("label_color", 0x334155)
        inputBackground = color("input_background", 0xFFFFFF)
        inputBorder = color("input_border_color", 0xE2E8F0)
        inputText = color("input_text_color", 0x0F172A)
        placeholder = color("placeholder_color", 0x94A3B8)
        accent = color("accent_color", 0x0284C7)
        buttonBackground = color("button_background", 0x0284C7)
        buttonText = color("button_text_color", 0xFFFFFF)
        buttonLabel = d.text("button_text", "Submit")
        buttonFullWidth = d.flag("button_full_width")
        maxWidth = CGFloat(min(max(d.int("max_width", 560), FormLimits.width.lowerBound), FormLimits.width.upperBound))
        gap = d.text("spacing") == "compact" ? 10 : d.text("spacing") == "relaxed" ? 22 : 16
        layout = Layout(rawValue: d.text("layout")) ?? .card
        shadow = d.flag("shadow", true) && layout == .card
        focus = d.text("mode") == "focus"
        centered = d.text("align") == "center"
        showProgress = d.flag("show_progress", true)
        backgroundSize = ["contain", "tile"].contains(d.text("background_size")) ? d.text("background_size") : "cover"
        backgroundOverlay = Double(min(100, max(0, d.int("background_overlay", 0)))) / 100
        headerEnabled = d.flag("header_enabled")
        headerTitle = d.text("header_title")
        headerInline = d.text("header_placement") == "inline"
        headerAlign = HeaderAlign(rawValue: d.text("header_align")) ?? (centered ? .center : .left)
        headerSticky = d.flag("header_sticky") && !headerInline
        headerShowLogo = d.flag("header_show_logo", true)
        headerBackground = WorkspaceColorPicker.color(d.text("header_background", d.text("form_background")), fallback: .white)
        coverTitle = d.text("cover_title")
        coverSubtitle = d.text("cover_subtitle")
        logoHeight = d.text("logo_size") == "sm" ? 24 : d.text("logo_size") == "lg" ? 52 : 36
        logoOnPage = d.text("logo_position") == "page" && layout == .card
    }

    func font(_ size: CGFloat, _ weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> Font {
        FormFonts.font(fontID, size: size, weight: weight, relativeTo: style)
    }
}

enum FormFonts {
    struct Entry: Identifiable {
        let id: String
        let label: String
        let postScript: String?
        let design: Font.Design
    }

    /// Keep in sync with `FONT_CATALOG`. Web fonts that are not installed render in the closest system design.
    static let catalog: [Entry] = [
        .init(id: "system", label: "System", postScript: nil, design: .default),
        .init(id: "inter", label: "Inter", postScript: "Inter-Regular", design: .default),
        .init(id: "serif", label: "Serif", postScript: nil, design: .serif),
        .init(id: "mono", label: "Mono", postScript: nil, design: .monospaced),
        .init(id: "manrope", label: "Manrope", postScript: "Manrope-Regular", design: .rounded),
        .init(id: "sora", label: "Sora", postScript: "Sora-Regular", design: .default),
        .init(id: "fraunces", label: "Fraunces", postScript: "Fraunces-Regular", design: .serif),
        .init(id: "space-grotesk", label: "Space Grotesk", postScript: "SpaceGrotesk-Regular", design: .monospaced)
    ]

    static func font(_ id: String, size: CGFloat, weight: Font.Weight, relativeTo style: Font.TextStyle) -> Font {
        let entry = catalog.first { $0.id == id } ?? catalog[0]
        if let name = entry.postScript, UIFont(name: name, size: size) != nil {
            return .custom(name, size: size, relativeTo: style).weight(weight)
        }
        return .system(style, design: entry.design).weight(weight)
    }
}

struct FormThemePreset: Identifiable {
    let id: String
    let label: String
    let patch: WorkspaceDocument

    static let colorKeys = ["page_background", "page_background_end", "form_background", "text_color", "label_color",
                            "input_background", "input_border_color", "input_text_color", "placeholder_color",
                            "accent_color", "button_background", "button_text_color"]

    private static func make(_ id: String, _ label: String, font: String, colors: [String], radius: Int, shadow: Bool,
                             end: String? = nil, fullWidth: Bool = false) -> Self {
        let keys = ["page_background", "form_background", "text_color", "label_color", "input_background",
                    "input_border_color", "input_text_color", "placeholder_color", "accent_color",
                    "button_background", "button_text_color"]
        var patch: WorkspaceDocument = ["font_family": .string(font), "border_radius": .integer(radius), "shadow": .bool(shadow)]
        for (key, value) in zip(keys, colors) { patch[key] = .string(value) }
        if let end { patch["page_background_end"] = .string(end) }
        if fullWidth { patch["button_full_width"] = .bool(true) }
        return Self(id: id, label: label, patch: patch)
    }

    static let all: [Self] = [
        make("minimal", "Minimal", font: "system", colors: ["#ffffff", "#ffffff", "#0f172a", "#334155", "#ffffff", "#e2e8f0",
                                                            "#0f172a", "#94a3b8", "#0f172a", "#0f172a", "#ffffff"], radius: 8, shadow: false),
        make("soft-slate", "Soft slate", font: "inter", colors: ["#f1f5f9", "#ffffff", "#0f172a", "#475569", "#f8fafc", "#e2e8f0",
                                                                 "#0f172a", "#94a3b8", "#475569", "#334155", "#ffffff"], radius: 10, shadow: true),
        make("midnight", "Midnight", font: "inter", colors: ["#0f172a", "#1e293b", "#f1f5f9", "#cbd5e1", "#0f172a", "#334155",
                                                             "#f1f5f9", "#64748b", "#38bdf8", "#38bdf8", "#0f172a"], radius: 12, shadow: false),
        make("ocean", "Ocean", font: "sora", colors: ["#0c4a6e", "#ffffff", "#0f172a", "#334155", "#ffffff", "#e2e8f0",
                                                      "#0f172a", "#94a3b8", "#0284c7", "#0284c7", "#ffffff"], radius: 12, shadow: true, end: "#082f49"),
        make("sunset", "Sunset", font: "manrope", colors: ["#fb923c", "#ffffff", "#1e1b4b", "#44403c", "#ffffff", "#fde3d3",
                                                           "#1e1b4b", "#a8a29e", "#db2777", "#db2777", "#ffffff"], radius: 14, shadow: true, end: "#db2777"),
        make("paper", "Paper", font: "fraunces", colors: ["#faf7f2", "#faf7f2", "#1c1917", "#44403c", "#ffffff", "#d6d3d1",
                                                          "#1c1917", "#a8a29e", "#9a3412", "#1c1917", "#faf7f2"], radius: 4, shadow: false),
        make("bold", "Bold", font: "space-grotesk", colors: ["#f5f3ff", "#ffffff", "#1e1b4b", "#4c1d95", "#ffffff", "#ddd6fe",
                                                             "#1e1b4b", "#a5b4fc", "#7c3aed", "#7c3aed", "#ffffff"], radius: 14, shadow: true, fullWidth: true),
        make("glass", "Glass", font: "manrope", colors: ["#e0f2fe", "#ffffff", "#0f172a", "#334155", "#f8fafc", "#e2e8f0",
                                                         "#0f172a", "#94a3b8", "#6366f1", "#6366f1", "#ffffff"], radius: 16, shadow: true, end: "#ede9fe")
    ]

    /// Mirrors `applyThemePreset`: colors the preset does not set are cleared; structure is kept.
    func apply(to current: WorkspaceDocument) -> WorkspaceDocument {
        var next = current.merging(patch) { $1 }
        next["theme"] = .string(id)
        for key in Self.colorKeys where patch[key] == nil { next[key] = nil }
        for key in ["layout", "mode", "align", "show_progress", "max_width", "spacing", "button_text", "button_size"] {
            next[key] = current[key]
        }
        return next
    }
}

// MARK: - Validation

struct FormIssue: Identifiable, Hashable {
    var id: String { "\(fieldID ?? "form")|\(message)" }
    let fieldID: String?
    let message: String
}

enum FormValidation {
    private static func isSlug(_ text: String) -> Bool { (try? #/^[a-z0-9][a-z0-9_-]{0,39}$/#.wholeMatch(in: text)) != nil }
    private static func isHex(_ text: String) -> Bool { (try? #/^\#[a-fA-F0-9]{6}$/#.wholeMatch(in: text)) != nil }

    static func bytes(_ text: String) -> Int { text.trimmedField.utf8.count }

    /// Mirrors `ValidateFormFields`, so a save never round-trips to learn about a mistake.
    static func fieldIssues(_ fields: [WorkspaceDocument]) -> [FormIssue] {
        var out: [FormIssue] = []
        if fields.count > FormLimits.maxFields {
            out.append(.init(fieldID: nil, message: "A form holds at most \(FormLimits.maxFields) blocks."))
        }
        var ids = Set<String>()
        var mapped = Set<String>()
        for (index, field) in fields.enumerated() {
            let id = field.recordID
            let kind = FormBlockKind(rawValue: field.text("type"))
            let name = field.text("label").trimmedField.isEmpty ? "Block \(index + 1)" : field.text("label").trimmedField
            func add(_ message: String) { out.append(.init(fieldID: id, message: "\(name): \(message)")) }
            if !isSlug(id) { add("its id must be a short lowercase slug.") }
            if !ids.insert(id).inserted { add("its id repeats another block's.") }
            guard let kind else { add("unknown block type \(field.text("type"))."); continue }
            if bytes(field.text("label")) > FormLimits.maxLabel { add("the label is too long.") }
            if bytes(field.text("placeholder")) > FormLimits.maxLabel || bytes(field.text("help_text")) > FormLimits.maxLabel {
                add("placeholder and help text must be at most \(FormLimits.maxLabel) characters.")
            }
            if bytes(field.text("value")) > FormLimits.maxText { add("the text is too long.") }
            if kind.isVisibleInput && field.text("label").trimmedField.isEmpty { add("a label is required.") }
            if kind.hasOptions {
                let options = field["options"]?.items.map { $0.text.trimmedField } ?? []
                if options.isEmpty { add("add at least one option.") }
                if options.count > FormLimits.maxOptions { add("at most \(FormLimits.maxOptions) options.") }
                if options.contains(where: { $0.isEmpty || $0.utf8.count > FormLimits.maxOption }) {
                    add("each option must be 1 to \(FormLimits.maxOption) characters.")
                }
                if Set(options).count != options.count { add("two options are the same.") }
            }
            let map = field.text("map_to").trimmedField
            if !map.isEmpty {
                if !kind.isInput { add("only input fields can fill a contact column.") }
                if !mapped.insert(map).inserted { add("another field already fills \(map.workspaceLabel).") }
            } else if kind == .email, !mapped.insert("email").inserted {
                add("another field already fills Email.")
            }
            if !["", "full", "half"].contains(field.text("width")) { add("width must be full or half.") }
            let rows = field.int("rows", 0)
            if rows < 0 || rows > 20 { add("rows must be between 0 and 20.") }
        }
        return out
    }

    static let designColorKeys = ["page_background", "page_background_end", "form_background", "text_color", "label_color",
                                  "input_background", "input_border_color", "input_text_color", "placeholder_color",
                                  "accent_color", "button_background", "button_text_color", "header_background"]

    static func designIssues(_ d: WorkspaceDocument) -> [FormIssue] {
        var out: [FormIssue] = []
        for key in designColorKeys {
            let value = d.text(key)
            if !value.isEmpty, value != "transparent", !isHex(value) {
                out.append(.init(fieldID: nil, message: "\(key.workspaceLabel) must be a #rrggbb color."))
            }
        }
        if bytes(d.text("header_title")) > FormLimits.maxLabel || bytes(d.text("cover_title")) > FormLimits.maxLabel {
            out.append(.init(fieldID: nil, message: "Header and cover titles must be at most \(FormLimits.maxLabel) characters."))
        }
        if bytes(d.text("cover_subtitle")) > FormLimits.maxText {
            out.append(.init(fieldID: nil, message: "The cover subtitle is too long."))
        }
        if bytes(d.text("button_text")) > FormLimits.maxLabel {
            out.append(.init(fieldID: nil, message: "The button label is too long."))
        }
        return out
    }

    static func settingsIssues(_ draft: WorkspaceDocument) -> [FormIssue] {
        var out: [FormIssue] = []
        let name = draft.text("name").trimmedField
        if name.isEmpty { out.append(.init(fieldID: nil, message: "Give the form a name.")) }
        if name.utf8.count > FormLimits.maxName { out.append(.init(fieldID: nil, message: "The name must be at most \(FormLimits.maxName) characters.")) }
        let redirect = draft.text("redirect_url").trimmedField
        if !redirect.isEmpty {
            let url = URLComponents(string: redirect)
            if url == nil || !["http", "https"].contains(url?.scheme?.lowercased() ?? "") || (url?.host ?? "").isEmpty || url?.user != nil {
                out.append(.init(fieldID: nil, message: "The redirect must be a full http(s) address."))
            }
        }
        let domains = draft.strings("allowed_domains")
        if domains.count > FormLimits.maxDomains {
            out.append(.init(fieldID: nil, message: "At most \(FormLimits.maxDomains) embed domains."))
        }
        if domains.contains(where: { $0.contains(" ") || $0.contains("@") }) {
            out.append(.init(fieldID: nil, message: "Embed domains are host names, like example.com."))
        }
        return out
    }

    /// What publishing needs, and what it only warns about, as the dashboard does.
    static func publishProblems(_ fields: [WorkspaceDocument]) -> (blocking: String?, warnings: [String]) {
        let kinds = fields.map(FormBlockKind.init(field:))
        guard kinds.contains(where: \.isVisibleInput) else {
            return ("Add at least one input field before publishing.", [])
        }
        var warnings: [String] = []
        if !kinds.contains(.email) {
            warnings.append("Without an email field, submissions are stored but never become contacts.")
        }
        let content = kinds.indices.filter { kinds[$0] != .pageBreak }
        if let first = content.first, let last = content.last,
           kinds.indices.contains(where: { kinds[$0] == .pageBreak && ($0 < first || $0 > last) }) {
            warnings.append("A page break before the first block or after the last one makes an empty page.")
        }
        return (nil, warnings)
    }

    /// The hosted page's own check (`validateField` in forms/src/FormRenderer.tsx).
    static func answerIssue(_ field: WorkspaceDocument, _ value: WorkspaceValue?) -> String? {
        let kind = FormBlockKind(field: field)
        let empty: Bool = switch kind {
        case .checkboxes: (value?.items ?? []).isEmpty
        case .checkbox: value != .bool(true)
        default: (value?.text ?? "").trimmedField.isEmpty
        }
        let label = field.text("label").trimmedField
        if field.flag("required") && empty { return "\(label.isEmpty ? "This field" : label) is required." }
        if kind == .email, let text = value?.text.trimmedField, !text.isEmpty,
           (try? #/^\S+@\S+\.\S+$/#.wholeMatch(in: text)) == nil {
            return "Enter a valid email address."
        }
        return nil
    }
}

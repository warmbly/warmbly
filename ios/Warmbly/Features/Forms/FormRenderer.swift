import SwiftUI
import UIKit

/// Uploaded brand images; only https object URLs are drawn.
struct FormAssets: Equatable {
    var logo: URL?
    var cover: URL?
    var background: URL?

    init(_ form: WorkspaceDocument) {
        func url(_ key: String) -> URL? {
            guard let url = URL(string: form.text(key)), url.scheme?.lowercased() == "https" else { return nil }
            return url
        }
        logo = url("logo_url")
        cover = url("cover_url")
        background = url("background_url")
    }
}

/// The page around a form: background, header, cover panel, card and logo, drawn from one resolved design.
struct FormSurface<Content: View>: View {
    let look: FormLook
    let assets: FormAssets
    var compact = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            if look.headerEnabled && !look.headerInline { header.frame(maxWidth: .infinity) }
            Group {
                if look.layout == .split {
                    let stack = compact ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
                    stack {
                        cover
                        panel.frame(maxWidth: .infinity)
                    }
                } else {
                    VStack(spacing: 16) {
                        if look.logoOnPage, !headerTakesLogo, let logo = assets.logo { logoView(logo) }
                        panel
                    }
                    .padding(.vertical, compact ? 16 : 32)
                    .padding(.horizontal, compact ? 12 : 24)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .background { backdrop.ignoresSafeArea() }
        .environment(\.colorScheme, .light)
    }

    private var headerTakesLogo: Bool { look.headerEnabled && look.headerShowLogo }

    private var panel: some View {
        VStack(alignment: look.centered ? .center : .leading, spacing: look.gap) {
            if look.headerEnabled && look.headerInline { header }
            if !headerTakesLogo, !look.logoOnPage, let logo = assets.logo { logoView(logo) }
            content()
        }
        .font(look.font(15))
        .foregroundStyle(look.text)
        .tint(look.accent)
        .padding(look.layout == .wide ? 4 : (compact ? 18 : 28))
        .frame(maxWidth: look.layout == .split ? .infinity : look.maxWidth, alignment: look.centered ? .center : .leading)
        .background {
            if look.layout != .wide {
                RoundedRectangle(cornerRadius: look.layout == .split ? 0 : look.radius)
                    .fill(look.formBackground)
                    .shadow(color: look.shadow ? Color.black.opacity(0.08) : .clear, radius: 12, y: 6)
            }
        }
    }

    @ViewBuilder private var header: some View {
        let logo = headerTakesLogo ? assets.logo : nil
        HStack(spacing: 12) {
            if look.headerAlign != .left { Spacer(minLength: 0) }
            if let logo { logoView(logo) }
            if look.headerAlign == .between { Spacer(minLength: 0) }
            if !look.headerTitle.isEmpty {
                Text(look.headerTitle).font(look.font(15, .semibold, relativeTo: .headline))
            } else if logo == nil {
                Text("Add a logo or a header title").font(look.font(13, relativeTo: .footnote)).foregroundStyle(look.placeholder)
            }
            if look.headerAlign != .between { Spacer(minLength: 0) }
        }
        .foregroundStyle(look.text)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(look.headerBackground)
        .overlay(alignment: .bottom) { look.inputBorder.frame(height: 1) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var cover: some View {
        ZStack(alignment: .bottomLeading) {
            look.accent.opacity(0.85)
            if let url = assets.cover {
                AsyncImage(url: url) { image in image.resizable().scaledToFill() } placeholder: { Color.clear }
                    .accessibilityHidden(true)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 6) {
                if !look.coverTitle.isEmpty { Text(look.coverTitle).font(look.font(24, .bold, relativeTo: .title2)) }
                if !look.coverSubtitle.isEmpty { Text(look.coverSubtitle).font(look.font(15, relativeTo: .body)) }
            }
            .foregroundStyle(.white)
            .padding(20)
        }
        .frame(maxWidth: compact ? .infinity : 380, minHeight: compact ? 180 : 520)
        .clipped()
    }

    @ViewBuilder private var backdrop: some View {
        ZStack {
            if let end = look.pageBackgroundEnd {
                LinearGradient(colors: [look.pageBackground, end], startPoint: .top, endPoint: .bottom)
            } else {
                look.pageBackground
            }
            if let url = assets.background {
                AsyncImage(url: url) { image in
                    switch look.backgroundSize {
                    case "contain": image.resizable().scaledToFit()
                    case "tile": image.resizable(resizingMode: .tile)
                    default: image.resizable().scaledToFill()
                    }
                } placeholder: { Color.clear }
                .accessibilityHidden(true)
                look.pageBackground.opacity(look.backgroundOverlay)
            }
        }
        .clipped()
    }

    private func logoView(_ url: URL) -> some View {
        AsyncImage(url: url) { image in image.resizable().scaledToFit() } placeholder: { ProgressView() }
            .frame(height: look.logoHeight)
            .accessibilityLabel("Logo")
    }
}

/// One block as a visitor sees it. With `answer` it is a live control; without, a static likeness.
struct FormBlockView: View {
    let field: WorkspaceDocument
    let look: FormLook
    var answer: Binding<WorkspaceValue?>?
    var error: String?
    var pageNumber = 0
    var builder = false

    private var kind: FormBlockKind { FormBlockKind(field: field) }
    private var label: String { field.text("label") }

    var body: some View {
        switch kind {
        case .heading:
            Text(label.isEmpty ? "Heading" : label)
                .font(look.font(22, .bold, relativeTo: .title2))
                .frame(maxWidth: .infinity, alignment: look.centered ? .center : .leading)
                .multilineTextAlignment(look.centered ? .center : .leading)
                .accessibilityAddTraits(.isHeader)
        case .paragraph:
            Text(field.text("value", "Text block"))
                .font(look.font(15))
                .frame(maxWidth: .infinity, alignment: look.centered ? .center : .leading)
                .multilineTextAlignment(look.centered ? .center : .leading)
        case .divider:
            look.inputBorder.frame(height: 1).padding(.vertical, 4).accessibilityLabel("Divider")
        case .pageBreak:
            HStack(spacing: 8) {
                look.accent.opacity(0.35).frame(height: 1)
                Text(pageTitle).font(.caption.weight(.medium)).foregroundStyle(look.accent)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(look.accent.opacity(0.1), in: Capsule())
                    .fixedSize()
                look.accent.opacity(0.35).frame(height: 1)
            }
            .padding(.vertical, 4)
        case .hidden:
            Text("Hidden field · \(field.recordID)\(field.text("value").isEmpty ? "" : " = \(field.text("value"))") (not shown to visitors)")
                .font(.caption).foregroundStyle(look.placeholder)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: look.inputRadius).strokeBorder(look.inputBorder, style: .init(lineWidth: 1, dash: [4, 3])))
        case .checkbox:
            VStack(alignment: .leading, spacing: 6) {
                optionRow(field.text("placeholder", label.isEmpty ? "I agree" : label) + (field.flag("required") ? " *" : ""),
                          checked: answer?.wrappedValue == .bool(true), radio: false) {
                    answer?.wrappedValue = .bool(answer?.wrappedValue != .bool(true))
                }
                footer
            }
        default:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 2) {
                    Text(label.isEmpty ? "Untitled" : label).italic(label.isEmpty)
                    if field.flag("required") { Text("*").foregroundStyle(Color(hex: 0xE11D48)).accessibilityLabel("required") }
                }
                .font(look.font(14, .medium, relativeTo: .subheadline))
                .foregroundStyle(label.isEmpty ? look.placeholder : look.label)
                control
                footer
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var pageTitle: String {
        let title = field.text("label")
        return pageNumber > 0 ? "Page \(pageNumber)\(title.isEmpty ? "" : " · \(title)")" : (title.isEmpty ? "Page break" : title)
    }

    @ViewBuilder private var footer: some View {
        if !field.text("help_text").isEmpty {
            Text(field.text("help_text")).font(look.font(12.5, relativeTo: .footnote)).foregroundStyle(look.placeholder)
        }
        if let error {
            Label(error, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(Color(hex: 0xE11D48))
        }
    }

    @ViewBuilder private var control: some View {
        switch kind {
        case .select:
            Menu {
                Button("Clear") { answer?.wrappedValue = .string("") }
                ForEach(field.strings("options"), id: \.self) { option in
                    Button(option) { answer?.wrappedValue = .string(option) }
                }
            } label: {
                HStack {
                    let value = answer?.wrappedValue?.text ?? ""
                    Text(value.isEmpty ? field.text("placeholder", "Select…") : value)
                        .foregroundStyle(value.isEmpty ? look.placeholder : look.inputText)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(look.placeholder)
                }
                .inputBox(look)
            }
            .disabled(answer == nil)
        case .radio, .checkboxes:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(field.strings("options"), id: \.self) { option in
                    let chosen = kind == .radio ? answer?.wrappedValue?.text == option : (answer?.wrappedValue?.strings ?? []).contains(option)
                    optionRow(option, checked: chosen, radio: kind == .radio) {
                        if kind == .radio {
                            answer?.wrappedValue = .string(option)
                        } else {
                            var values = answer?.wrappedValue?.strings ?? []
                            if chosen { values.removeAll { $0 == option } } else { values.append(option) }
                            answer?.wrappedValue = .strings(values)
                        }
                    }
                }
            }
        case .date:
            if let answer {
                DatePicker(label, selection: Binding(
                    get: { (try? Date.ISO8601FormatStyle().year().month().day().parse(answer.wrappedValue?.text ?? "")) ?? .now },
                    set: { answer.wrappedValue = .string($0.ISO8601Format(.iso8601.year().month().day())) }
                ), displayedComponents: .date)
                .labelsHidden()
                .frame(maxWidth: .infinity, alignment: .leading)
                .inputBox(look)
            } else {
                HStack {
                    Text(field.text("placeholder", "mm/dd/yyyy")).foregroundStyle(look.placeholder)
                    Spacer()
                    Image(systemName: "calendar").foregroundStyle(look.placeholder)
                }
                .inputBox(look)
            }
        default:
            if let answer {
                TextField(text: Binding(get: { answer.wrappedValue?.text ?? "" }, set: { answer.wrappedValue = .string($0) }),
                          prompt: Text(field.text("placeholder")).foregroundStyle(look.placeholder), axis: .vertical) {
                    Text(label)
                }
                .lineLimit(kind == .textarea ? max(2, field.int("rows", 4)) : 1, reservesSpace: kind == .textarea)
                .keyboardType(keyboard)
                .textContentType(contentType)
                .textInputAutocapitalization(kind == .email ? .never : .sentences)
                .foregroundStyle(look.inputText)
                .inputBox(look)
            } else {
                Text(field.text("placeholder", " "))
                    .foregroundStyle(look.placeholder)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: kind == .textarea ? CGFloat(max(2, field.int("rows", 4))) * 20 : nil,
                           alignment: .topLeading)
                    .inputBox(look)
            }
        }
    }

    private var keyboard: UIKeyboardType {
        switch kind {
        case .email: .emailAddress
        case .phone: .phonePad
        case .number: .decimalPad
        default: .default
        }
    }

    private var contentType: UITextContentType? {
        switch field.text("map_to") {
        case "email": .emailAddress
        case "first_name": .givenName
        case "last_name": .familyName
        case "company": .organizationName
        case "phone": .telephoneNumber
        default: kind == .email ? .emailAddress : nil
        }
    }

    private func optionRow(_ title: String, checked: Bool, radio: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: radio ? (checked ? "largecircle.fill.circle" : "circle") : (checked ? "checkmark.square.fill" : "square"))
                    .foregroundStyle(checked ? look.accent : look.inputBorder)
                    .accessibilityHidden(true)
                Text(title).foregroundStyle(look.text).multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(answer == nil)
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}

private extension View {
    func inputBox(_ look: FormLook) -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(look.inputBackground, in: RoundedRectangle(cornerRadius: look.inputRadius))
            .overlay(RoundedRectangle(cornerRadius: look.inputRadius).strokeBorder(look.inputBorder))
    }
}

/// The form's primary button as the hosted page draws it.
struct FormSubmitButton: View {
    let look: FormLook
    var title: String?
    var action: (() -> Void)?

    var body: some View {
        let label = Text(title ?? look.buttonLabel)
            .font(look.font(look.buttonFontSize, .semibold, relativeTo: .headline))
            .foregroundStyle(look.buttonText)
            .padding(look.buttonPadding)
            .frame(maxWidth: look.buttonFullWidth ? .infinity : nil)
            .background(look.buttonBackground, in: RoundedRectangle(cornerRadius: look.inputRadius))
        if let action {
            Button(action: action) { label }.buttonStyle(.plain)
        } else {
            label.accessibilityHidden(true)
        }
    }
}

/// Lays a row of one or two blocks side by side, stacking when they would not fit.
struct FormRowLayout<Content: View>: View {
    let gap: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: gap) { content() }
            VStack(alignment: .leading, spacing: gap) { content() }
        }
    }
}

import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Shared by labels, segments and pipeline stages as well as form design.
struct WorkspaceColorPicker: View {
    let title: String
    @Binding var hex: String

    nonisolated static func color(_ string: String, fallback: Color) -> Color {
        if string == "transparent" { return .clear }
        guard string.count == 7, string.hasPrefix("#"), let value = UInt32(string.dropFirst(), radix: 16) else { return fallback }
        return Color(hex: value)
    }

    nonisolated static func hex(_ color: Color) -> String? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        let rgb = [r, g, b].map { Int((min(1, max(0, $0)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", rgb[0], rgb[1], rgb[2])
    }

    var body: some View {
        ColorPicker(title, selection: Binding(get: { Self.color(hex, fallback: WTheme.accent) }, set: { color in
            if let value = Self.hex(color) { hex = value }
        }), supportsOpacity: false)
    }
}

/// Every value the dashboard's Design tab edits, with presets, fonts and the three brand images.
struct FormDesignPanel: View {
    @Environment(AppEnvironment.self) private var env
    @Bindable var store: FormEditorStore
    let canEdit: Bool

    private static let colors: [(String, String, UInt32)] = [
        ("page_background", "Page", 0xF8FAFC), ("page_background_end", "Page gradient end", 0xF8FAFC),
        ("form_background", "Form surface", 0xFFFFFF), ("text_color", "Text", 0x0F172A), ("label_color", "Labels", 0x334155),
        ("input_background", "Input fill", 0xFFFFFF), ("input_border_color", "Input border", 0xE2E8F0),
        ("input_text_color", "Input text", 0x0F172A), ("placeholder_color", "Placeholder", 0x94A3B8),
        ("accent_color", "Accent", 0x0284C7), ("button_background", "Button", 0x0284C7), ("button_text_color", "Button text", 0xFFFFFF)
    ]

    private var design: WorkspaceDocument { store.design }
    private var look: FormLook { FormLook(design) }

    var body: some View {
        Form {
            let issues = FormValidation.designIssues(design)
            if !issues.isEmpty {
                Section { ForEach(issues) { Label($0.message, systemImage: "exclamationmark.triangle").foregroundStyle(WTheme.negative) } }
            }
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(FormThemePreset.all) { preset in presetButton(preset) }
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("Theme")
            } footer: {
                Text("A theme sets fonts, colors and corners. Your layout, mode, width, spacing and button label stay.")
            }
            Section("Layout") {
                choice("layout", "Layout", [("card", "Card"), ("wide", "Wide"), ("split", "Split cover")], fallback: "card")
                choice("mode", "Mode", [("classic", "Pages"), ("focus", "One question at a time")], fallback: "classic")
                choice("align", "Alignment", [("left", "Left"), ("center", "Center")], fallback: "left", segmented: true)
                choice("spacing", "Spacing", [("compact", "Compact"), ("normal", "Normal"), ("relaxed", "Relaxed")], fallback: "normal", segmented: true)
                slider("max_width", "Form width", range: FormLimits.width, step: 20, fallback: 560, unit: "pt")
                slider("border_radius", "Corner radius", range: FormLimits.radius, step: 1, fallback: 10, unit: "pt")
                toggle("shadow", "Shadow", fallback: true).disabled(look.layout != .card)
                toggle("show_progress", "Progress bar", fallback: true)
            }
            Section("Font") {
                Picker("Font", selection: string("font_family", fallback: "system")) {
                    ForEach(FormFonts.catalog) { entry in
                        Text(entry.label).font(FormFonts.font(entry.id, size: 17, weight: .regular, relativeTo: .body)).tag(entry.id)
                    }
                }
                .pickerStyle(.navigationLink)
            }
            Section {
                ForEach(Self.colors, id: \.0) { key, title, fallback in colorRow(key, title, fallback) }
            } header: {
                Text("Colors")
            } footer: {
                Text("Reset returns a color to the theme default. A page gradient end turns the page into a vertical fade.")
            }
            Section("Button") {
                text("button_text", "Label", prompt: "Submit", limit: FormLimits.maxLabel)
                choice("button_size", "Size", [("sm", "Small"), ("md", "Medium"), ("lg", "Large")], fallback: "md", segmented: true)
                toggle("button_full_width", "Full width")
            }
            Section("Header") {
                toggle("header_enabled", "Show a header")
                if design.flag("header_enabled") {
                    text("header_title", "Title", prompt: "Optional", limit: FormLimits.maxLabel)
                    colorRow("header_background", "Background", 0xFFFFFF)
                    choice("header_placement", "Placement", [("page", "Across the page"), ("inline", "With the form")], fallback: "page")
                    choice("header_align", "Alignment", [("left", "Left"), ("center", "Center"), ("between", "Spread")],
                           fallback: look.centered ? "center" : "left", segmented: true)
                    toggle("header_sticky", "Stay visible while scrolling").disabled(look.headerInline)
                    toggle("header_show_logo", "Carry the logo", fallback: true)
                }
            }
            FormAssetSection(store: store, kind: .logo, canEdit: canEdit) {
                choice("logo_size", "Logo size", [("sm", "Small"), ("md", "Medium"), ("lg", "Large")], fallback: "md", segmented: true)
                choice("logo_position", "Logo position", [("card", "On the form"), ("page", "Above the card")], fallback: "card")
                    .disabled(look.layout != .card)
            }
            FormAssetSection(store: store, kind: .cover, canEdit: canEdit) {
                text("cover_title", "Cover title", prompt: "Optional", limit: FormLimits.maxLabel)
                text("cover_subtitle", "Cover subtitle", prompt: "Optional", long: true, limit: FormLimits.maxText)
                if look.layout != .split {
                    Text("The cover shows with the Split cover layout.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            FormAssetSection(store: store, kind: .background, canEdit: canEdit) {
                choice("background_size", "Image fit", [("cover", "Fill"), ("contain", "Fit"), ("tile", "Tile")], fallback: "cover", segmented: true)
                slider("background_overlay", "Veil", range: 0...100, step: 5, fallback: 0, unit: "%")
            }
        }
        .disabled(!canEdit)
    }

    // MARK: Controls

    private func presetButton(_ preset: FormThemePreset) -> some View {
        let sample = FormLook(preset.apply(to: design))
        let active = design.text("theme") == preset.id
        return Button { store.applyPreset(preset) } label: {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(LinearGradient(colors: [sample.pageBackground, sample.pageBackgroundEnd ?? sample.pageBackground],
                                                                           startPoint: .top, endPoint: .bottom))
                    VStack(alignment: .leading, spacing: 4) {
                        Capsule().fill(sample.label).frame(width: 28, height: 4)
                        RoundedRectangle(cornerRadius: 3).strokeBorder(sample.inputBorder).background(sample.inputBackground).frame(height: 10)
                        Capsule().fill(sample.buttonBackground).frame(width: 30, height: 8)
                    }
                    .padding(8)
                    .background(sample.formBackground, in: RoundedRectangle(cornerRadius: 6))
                    .padding(8)
                }
                .frame(width: 92, height: 72)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(active ? WTheme.accent : WTheme.hairlineStrong, lineWidth: active ? 2 : 1))
                Text(preset.label).font(.caption.weight(active ? .semibold : .regular)).foregroundStyle(WTheme.ink)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(preset.label) theme")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func string(_ key: String, fallback: String) -> Binding<String> {
        let source = store.designBinding(key)
        return Binding(get: { source.wrappedValue.text(key, fallback) }, set: { value in
            var next = source.wrappedValue
            next[key] = .string(value)
            source.wrappedValue = next
        })
    }

    @ViewBuilder private func choice(_ key: String, _ title: String, _ values: [(String, String)], fallback: String, segmented: Bool = false) -> some View {
        let picker = Picker(title, selection: string(key, fallback: fallback)) {
            ForEach(values, id: \.0) { Text($0.1).tag($0.0) }
        }
        if segmented {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                picker.pickerStyle(.segmented).labelsHidden()
            }
        } else {
            picker.pickerStyle(.menu)
        }
    }

    private func toggle(_ key: String, _ title: String, fallback: Bool = false) -> some View {
        let source = store.designBinding(key)
        return Toggle(title, isOn: Binding(get: { source.wrappedValue.flag(key, fallback) }, set: { value in
            var next = source.wrappedValue
            next[key] = .bool(value)
            source.wrappedValue = next
        }))
    }

    private func slider(_ key: String, _ title: String, range: ClosedRange<Int>, step: Int, fallback: Int, unit: String) -> some View {
        let source = store.designBinding(key)
        let value = Binding<Double>(get: { Double(min(max(source.wrappedValue.int(key, fallback), range.lowerBound), range.upperBound)) },
                                    set: { newValue in
                                        var next = source.wrappedValue
                                        next[key] = .integer(Int(newValue.rounded()))
                                        source.wrappedValue = next
                                    })
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue)) \(unit)").monospacedDigit().foregroundStyle(.secondary)
                if source.wrappedValue[key] != nil {
                    Button("Reset \(title)", systemImage: "arrow.uturn.backward") {
                        var next = source.wrappedValue
                        next[key] = nil
                        source.wrappedValue = next
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            Slider(value: value, in: Double(range.lowerBound)...Double(range.upperBound), step: Double(step)) { Text(title) }
                .accessibilityValue("\(Int(value.wrappedValue)) \(unit == "%" ? "percent" : "points")")
        }
    }

    private func text(_ key: String, _ title: String, prompt: String, long: Bool = false, limit: Int) -> some View {
        let source = store.designBinding(key)
        let value = Binding<String>(get: { source.wrappedValue.text(key) }, set: { newValue in
            var next = source.wrappedValue
            next[key] = newValue.isEmpty ? nil : .string(newValue)
            source.wrappedValue = next
        })
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            TextField(title, text: value, prompt: Text(prompt), axis: .vertical).lineLimit(long ? 2...8 : 1...3)
            if FormValidation.bytes(value.wrappedValue) > limit {
                Text("At most \(limit) characters.").font(.caption).foregroundStyle(WTheme.negative)
            }
        }
    }

    private func colorRow(_ key: String, _ title: String, _ fallback: UInt32) -> some View {
        let source = store.designBinding(key)
        let raw = source.wrappedValue.text(key)
        let set: (String?) -> Void = { value in
            var next = source.wrappedValue
            next[key] = value.map(WorkspaceValue.string)
            source.wrappedValue = next
        }
        return HStack {
            ColorPicker(selection: Binding(get: { WorkspaceColorPicker.color(raw, fallback: Color(hex: fallback)) },
                                           set: { if let hex = WorkspaceColorPicker.hex($0) { set(hex) } }),
                        supportsOpacity: false) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(raw.isEmpty ? "Default" : raw).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            Menu {
                Button("Reset to default", systemImage: "arrow.uturn.backward") { set(nil) }.disabled(raw.isEmpty)
                if ["form_background", "input_background", "header_background", "page_background_end"].contains(key) {
                    Button("Transparent", systemImage: "square.dashed") { set("transparent") }
                }
                Button("Enter hex…", systemImage: "number") { hexEntry = (key, raw) }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }
            .accessibilityLabel("\(title) options")
        }
        .alert("Hex color", isPresented: Binding(get: { hexEntry?.key == key }, set: { if !$0 { hexEntry = nil } })) {
            TextField("#rrggbb", text: Binding(get: { hexEntry?.value ?? "" }, set: { hexEntry?.value = $0 }))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Apply") {
                var value = (hexEntry?.value ?? "").trimmedField.lowercased()
                if !value.hasPrefix("#") { value = "#" + value }
                if (try? #/^\#[0-9a-f]{6}$/#.wholeMatch(in: value)) != nil { set(value) }
                hexEntry = nil
            }
            Button("Cancel", role: .cancel) { hexEntry = nil }
        } message: {
            Text("Six hex digits, like #0284c7.")
        }
    }

    @State private var hexEntry: (key: String, value: String)?
}

/// One brand image. Uploads save at once; photos are re-encoded on device, which also drops location metadata.
enum FormAssetKind: String {
    case logo, cover, background
    var title: String { self == .background ? "Background image" : rawValue.workspaceLabel }
    var urlKey: String { rawValue + "_url" }
    var maxBytes: Int { self == .logo ? FormLimits.logoBytes : FormLimits.imageBytes }
    var maxPixels: CGFloat { CGFloat(self == .logo ? FormLimits.logoPixels : FormLimits.imagePixels) }
}

struct FormAssetSection<Extra: View>: View {
    typealias Kind = FormAssetKind
    typealias Ticket = FormEditorStore.AssetTicket

    @Environment(AppEnvironment.self) private var env
    @Bindable var store: FormEditorStore
    let kind: Kind
    let canEdit: Bool
    @ViewBuilder let extra: () -> Extra
    @State private var photo: PhotosPickerItem?
    @State private var choosingPhoto = false
    @State private var importing = false
    /// Bound when a picker opens; its result is only used for that form, image, asset and access.
    @State private var chosen: Ticket?
    @State private var removing: Ticket?
    @State private var replacing: Replacement?
    @State private var action = WorkspaceAction()

    /// A prepared image waiting on the member's choice to replace the live one.
    private struct Replacement {
        let ticket: Ticket
        let file: APIClient.UploadFile
    }

    private var url: URL? {
        guard let url = URL(string: store.server.text(kind.urlKey)), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    private var saving: Bool { store.assetChanges.contains(kind) || action.busy }

    var body: some View {
        Section {
            if let url {
                AsyncImage(url: url) { image in image.resizable().scaledToFit() } placeholder: { ProgressView() }
                    .frame(maxWidth: .infinity, maxHeight: kind == .logo ? 80 : 160)
                    .accessibilityLabel("Current \(kind.title.lowercased())")
            }
            if canEdit {
                Button(url == nil ? "Choose from Photos" : "Replace from Photos", systemImage: "photo") { open { _ in choosingPhoto = true } }
                    .disabled(saving)
                Button("Choose a file", systemImage: "folder") { open { _ in importing = true } }
                    .disabled(saving)
                if url != nil {
                    Button("Remove \(kind.title.lowercased())", systemImage: "trash", role: .destructive) { open { removing = $0 } }
                        .disabled(saving)
                }
            }
            extra()
        } header: {
            Text(kind.title)
        } footer: {
            Text("PNG or JPG up to \(ByteCountFormatter.string(fromByteCount: Int64(kind.maxBytes), countStyle: .file)) and \(Int(kind.maxPixels)) px. Images save right away; Undo does not bring back a replaced image.")
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) {
            guard let item = photo else { return }
            photo = nil
            guard let ticket = take() else { return }
            picked(ticket, name: kind.rawValue) {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw WorkspaceIssue("That photo couldn't be read.") }
                return data
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.png, .jpeg, .image]) { result in
            // Closing the picker is not a failure.
            if case .failure(let error) = result, (error as? CocoaError)?.code == .userCancelled { chosen = nil; return }
            guard let ticket = take() else { return }
            let name = (try? result.get())?.deletingPathExtension().lastPathComponent ?? kind.rawValue
            picked(ticket, name: name) {
                try await WorkspaceUpload.readFile(url: try result.get(), field: "file", maxBytes: 20 * 1024 * 1024).data
            }
        }
        .confirmationDialog("Remove the \(kind.title.lowercased())?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { ticket in
            Button("Remove", role: .destructive) { commit(ticket, file: nil) }
        } message: { _ in
            Text(store.isPublished ? "The live form changes right away." : "This takes effect immediately.")
        }
        .confirmationDialog("Replace the live \(kind.title.lowercased())?", isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }),
                            titleVisibility: .visible, presenting: replacing) { held in
            Button("Replace") { commit(held.ticket, file: held.file) }
            Button("Keep the current one", role: .cancel) {}
        } message: { _ in
            Text("This form is published, so visitors see the new image right away. Undo can't bring back the current one.")
        }
        .onChange(of: env.session.shellIdentity) { forget() }
        .onChange(of: env.session.clientPreviewSignIn) { forget() }
        .onChange(of: env.session.workspaceOwner) { forget() }
        .workspaceAction(action)
    }

    /// Binds the choice to the form on screen before any picker or prompt opens.
    private func open(_ present: (Ticket) -> Void) {
        guard let ticket = store.assetTicket(kind) else {
            action.error = store.assetChanges.contains(kind)
                ? "The \(kind.title.lowercased()) is still saving. Try again when it finishes."
                : "This form can't be changed right now. Reload it and try again."
            return
        }
        chosen = ticket
        present(ticket)
    }

    /// The choice a picker returned to; one that went stale is dropped with an explanation.
    private func take() -> Ticket? {
        defer { chosen = nil }
        guard let chosen else { return nil }
        guard store.assetCurrent(chosen) else {
            action.error = FormEditorStore.assetOutdated
            return nil
        }
        return chosen
    }

    /// Who, where and which access changed: every open choice for this image ends without a change.
    private func forget() {
        chosen = nil
        removing = nil
        replacing = nil
        choosingPhoto = false
        importing = false
    }

    private func picked(_ ticket: Ticket, name: String, load: @escaping @MainActor () async throws -> Data) {
        action.run({
            guard store.assetCurrent(ticket) else { throw WorkspaceIssue(FormEditorStore.assetOutdated) }
            let file = try Self.prepare(try await load(), kind: kind, name: name)
            guard store.assetCurrent(ticket) else { throw WorkspaceIssue(FormEditorStore.assetOutdated) }
            if !ticket.current.isEmpty && store.isPublished {
                replacing = Replacement(ticket: ticket, file: file)
                return
            }
            try await store.changeAsset(env.api, ticket, file: file)
        }, in: ticket.scope.owner.orgID)
    }

    /// Sends what was confirmed; the store rechecks the choice before and after, including on a fresh-sign-in retry.
    private func commit(_ ticket: Ticket, file: APIClient.UploadFile?) {
        removing = nil
        replacing = nil
        action.run({ try await store.changeAsset(env.api, ticket, file: file) }, in: ticket.scope.owner.orgID)
    }

    /// Re-encodes to PNG (logos with transparency) or JPEG within the server's byte and pixel caps.
    static func prepare(_ data: Data, kind: Kind, name: String) throws -> APIClient.UploadFile {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else { throw WorkspaceIssue("Choose a PNG or JPG image.") }
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let ratio = min(1, kind.maxPixels / max(pixels.width, pixels.height))
        // A very thin image still keeps at least one pixel on each side.
        let size = CGSize(width: max(1, floor(pixels.width * ratio)), height: max(1, floor(pixels.height * ratio)))
        guard size.width.isFinite, size.height.isFinite else { throw WorkspaceIssue("Choose a PNG or JPG image.") }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let hasAlpha: Bool = {
            guard let alpha = image.cgImage?.alphaInfo else { return false }
            return ![.none, .noneSkipFirst, .noneSkipLast].contains(alpha)
        }()
        format.opaque = !hasAlpha
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        let safeName = String(name.prefix(60).map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" })
        if hasAlpha, let png = drawn.pngData(), png.count <= kind.maxBytes {
            return .init(field: "file", filename: "\(safeName).png", mimeType: "image/png", data: png)
        }
        for quality in [0.9, 0.8, 0.7, 0.55, 0.4] {
            if let jpeg = drawn.jpegData(compressionQuality: quality), jpeg.count <= kind.maxBytes {
                return .init(field: "file", filename: "\(safeName).jpg", mimeType: "image/jpeg", data: jpeg)
            }
        }
        throw WorkspaceIssue("That image is too large even after compressing. Try a smaller one.")
    }
}

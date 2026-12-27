import SwiftUI
import UIKit

// Shared email body editor (formatted, HTML source, plain text); HTML is rewritten only around formatted edits, other markup keeps its source.

/// What the editor holds, for its defaults and copy.
enum EmailEditorKind: Sendable {
    /// A message body: new paragraphs are <p>, as the campaign editor writes them.
    case email
    /// A mailbox signature: new lines are <div>, as the web signature editor writes them.
    case signature

    var defaultLeaf: String { self == .signature ? "div" : "p" }
    var noun: String { self == .signature ? "signature" : "email" }
    /// The unit its size limits are in: a mailbox stores signatures by rune count, drafts and sends by UTF-8 bytes.
    var limitUnit: EmailLimitUnit { self == .signature ? .characters : .bytes }
}

/// How an editor size limit is counted.
enum EmailLimitUnit: Sendable {
    /// Unicode scalars, as Go counts runes.
    case characters
    /// UTF-8 bytes.
    case bytes

    func count(_ text: String) -> Int {
        switch self {
        case .characters: text.unicodeScalars.count
        case .bytes: text.utf8.count
        }
    }

    /// "1,204 / 2,000" for characters, "95.2 / 100 KB" for bytes.
    func label(_ count: Int, of limit: Int) -> String {
        switch self {
        case .characters: "\(count.formatted()) / \(limit.formatted())"
        case .bytes: "\(ComposerBody.kilobytes(count)) / \(ComposerBody.kilobytes(limit)) KB"
        }
    }

    func spoken(_ count: Int, of limit: Int) -> String {
        switch self {
        case .characters:
            count > limit ? "\(count - limit) characters over the limit" : "\(count) of \(limit) characters"
        case .bytes:
            count > limit
                ? "\(ComposerBody.kilobytes(count - limit)) kilobytes over the limit"
                : "\(ComposerBody.kilobytes(count)) of \(ComposerBody.kilobytes(limit)) kilobytes"
        }
    }
}

/// Words the editor can put at the caret, such as a merge field.
struct EmailEditorInsertion: Identifiable, Hashable, Sendable {
    let label: String
    let token: String
    var id: String { token }

    init(_ label: String, token: String) {
        self.label = label
        self.token = token
    }

    /// The sender fields a signature can carry; a stored signature has them filled in per mailbox.
    static let senderFields: [EmailEditorInsertion] = [
        EmailEditorInsertion("First name", token: "{{.Sender.FirstName}}"),
        EmailEditorInsertion("Last name", token: "{{.Sender.LastName}}"),
        EmailEditorInsertion("Full name", token: "{{.Sender.Name}}"),
        EmailEditorInsertion("Email", token: "{{.Sender.Email}}"),
    ]
}

/// Email body field: a summary row opening the full editor, or inline; writes `html`, `plain` and `code` on confirm or edit.
struct NativeEmailEditor: View {
    enum Style: Sendable { case summary, inline }

    @Binding var plain: String
    @Binding var html: String
    var code: Binding<Bool>?
    var title: String
    var kind: EmailEditorKind
    var style: Style
    var insertions: [EmailEditorInsertion]
    var showLibrary: Bool
    var allowsSource: Bool
    var isEditable: Bool
    var htmlLimit: Int?
    var plainLimit: Int?
    var placeholder: String
    var toPlain: @MainActor (String) -> String
    /// Receives unconfirmed text when torn down from outside (switch, composer closing); never after Done, Cancel or discard.
    var onInterrupted: (@MainActor (_ plain: String, _ html: String) -> Void)?
    /// Offers writing and rewriting with AI in the full editor's formatted view; nil offers none.
    var ai: EmailEditorAI?
    /// Per-recipient AI blocks the full editor can insert and edit whole; nil offers none.
    var blocks: EmailEditorBlocks?

    init(
        plain: Binding<String>,
        html: Binding<String>,
        code: Binding<Bool>? = nil,
        title: String = "Message",
        kind: EmailEditorKind = .email,
        style: Style = .summary,
        insertions: [EmailEditorInsertion] = [],
        showLibrary: Bool = true,
        allowsSource: Bool = true,
        isEditable: Bool = true,
        htmlLimit: Int? = nil,
        plainLimit: Int? = nil,
        placeholder: String? = nil,
        toPlain: @escaping @MainActor (String) -> String = { EmailPlainText.from(html: $0) },
        onInterrupted: (@MainActor (_ plain: String, _ html: String) -> Void)? = nil,
        ai: EmailEditorAI? = nil,
        blocks: EmailEditorBlocks? = nil
    ) {
        _plain = plain
        _html = html
        self.code = code
        self.title = title
        self.kind = kind
        self.style = style
        self.insertions = insertions
        self.showLibrary = showLibrary
        self.allowsSource = allowsSource
        self.isEditable = isEditable
        self.htmlLimit = htmlLimit
        self.plainLimit = plainLimit
        self.placeholder = placeholder ?? "No \(kind.noun) yet"
        self.toPlain = toPlain
        self.onInterrupted = onInterrupted
        self.ai = ai
        self.blocks = blocks
    }

    @State private var editing = false

    var body: some View {
        Group {
            if style == .inline, isEditable, !(code?.wrappedValue ?? false) {
                EmailInlineEditor(plain: $plain, html: $html, kind: kind, insertions: insertions, showLibrary: showLibrary,
                                  toPlain: toPlain, openFull: { editing = true })
            } else {
                summary
            }
        }
        .sheet(isPresented: $editing) {
            EmailEditorSheet(
                plain: $plain, html: $html, code: code, title: title, kind: kind, insertions: insertions,
                showLibrary: showLibrary, allowsSource: allowsSource, isEditable: isEditable,
                htmlLimit: htmlLimit, plainLimit: plainLimit, toPlain: toPlain, onInterrupted: onInterrupted,
                ai: ai, blocks: blocks
            )
        }
    }

    private var preview: String {
        let fromHTML = html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : toPlain(html)
        let text = fromHTML.isEmpty ? plain : fromHTML
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var badges: [String] {
        var out: [String] = []
        let hasHTML = !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasHTML { out.append(code?.wrappedValue == true ? "HTML source" : "Formatted") } else if !plain.isEmpty { out.append("Plain text only") }
        if hasHTML, !plain.isEmpty { out.append(plain.trimmingCharacters(in: .whitespacesAndNewlines) == toPlain(html) ? "Plain version generated" : "Separate plain version") }
        if html.contains("<img") { out.append("Images") }
        return out
    }

    private var summary: some View {
        Button { editing = true } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(WTheme.ink)
                    Spacer()
                    Text(isEditable ? "Edit" : "View").font(.system(size: 14, weight: .medium)).foregroundStyle(WTheme.accentDeep)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(WTheme.inkTertiary)
                }
                Text(preview.isEmpty ? placeholder : preview)
                    .font(.system(size: 14))
                    .foregroundStyle(preview.isEmpty ? WTheme.inkTertiary : WTheme.inkSecondary)
                    .lineLimit(5)
                    .multilineTextAlignment(.leading)
                if !badges.isEmpty {
                    Text(badges.joined(separator: " · ")).font(.system(size: 12)).foregroundStyle(WTheme.inkTertiary)
                }
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(isEditable ? "Opens the \(kind.noun) editor" : "Opens the \(kind.noun)")
    }
}

// MARK: - Inline

/// Inline formatted editor for short bodies; markup it would rewrite sends the member to the full editor.
private struct EmailInlineEditor: View {
    @Binding var plain: String
    @Binding var html: String
    let kind: EmailEditorKind
    let insertions: [EmailEditorInsertion]
    let showLibrary: Bool
    let toPlain: @MainActor (String) -> String
    let openFull: () -> Void

    @Environment(AppEnvironment.self) private var env
    @State private var controller = EmailRichTextController()
    @State private var seed: EmailHTMLReadResult?
    @State private var seedRevision = 0
    /// The HTML this editor last wrote; anything else arriving in `html` came from the caller.
    @State private var written: String?
    @State private var follows = true
    @State private var linking = false
    @State private var picking = false

    private var libraryAllowed: Bool { showLibrary && EmailImageAccess.canView(env.session) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let seed, seed.losses.isEmpty {
                EmailFormatBar(controller: controller, insertions: insertions, showLibrary: libraryAllowed,
                               compact: true, onLink: { linking = true }, onImage: { picking = true }, onImageEdit: openFull)
                Divider()
                EmailRichTextView(initial: seed.text, controller: controller, scrolls: false, minHeight: 120,
                                  onChange: { next in
                                      written = next
                                      html = next
                                      if follows { plain = toPlain(next) }
                                  }, onLinkRequest: { linking = true })
                    .id(seedRevision)
            } else if seed != nil {
                Text("This \(kind.noun) has markup that needs the full editor.")
                    .font(.system(size: 14)).foregroundStyle(WTheme.inkSecondary).padding(.vertical, 8)
            }
            Button("Open full editor", systemImage: "arrow.up.left.and.arrow.down.right", action: openFull)
                .font(.system(size: 14, weight: .medium))
                .frame(minHeight: 44)
        }
        .onAppear {
            guard seed == nil else { return }
            controller.defaultLeaf = kind.defaultLeaf
            reseed()
        }
        // A template, a booking link, the full editor's Done or another draft: show what the caller holds now.
        .onChange(of: html) { _, next in
            guard next != written else { return }
            reseed()
        }
        .onChange(of: libraryAllowed) { _, allowed in if !allowed { picking = false } }
        .emailLinkPrompt(isPresented: $linking, controller: controller)
        .sheet(isPresented: $picking) {
            EmailImageLibrarySheet { image, alt in controller.insertImage(url: image.url, alt: alt) }
        }
    }

    private func reseed() {
        let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        follows = trimmed.isEmpty || toPlain(html) == trimmed
        written = html
        seed = EmailHTMLReader.read(html)
        seedRevision += 1
    }
}

// MARK: - Full editor

private enum EmailEditorMode: String, CaseIterable, Identifiable {
    case visual, source, plain, preview
    var id: String { rawValue }
    var title: String {
        switch self {
        case .visual: "Formatted"
        case .source: "HTML"
        case .plain: "Plain text"
        case .preview: "Preview"
        }
    }
}

/// The full-screen editor. Edits a draft; Done writes it to the bindings, Cancel asks before discarding.
struct EmailEditorSheet: View {
    @Binding var plain: String
    @Binding var html: String
    var code: Binding<Bool>?
    let title: String
    let kind: EmailEditorKind
    let insertions: [EmailEditorInsertion]
    let showLibrary: Bool
    let allowsSource: Bool
    let isEditable: Bool
    let htmlLimit: Int?
    let plainLimit: Int?
    let toPlain: @MainActor (String) -> String
    var onInterrupted: (@MainActor (_ plain: String, _ html: String) -> Void)? = nil
    var ai: EmailEditorAI? = nil
    var blocks: EmailEditorBlocks? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env
    /// Done, Cancel or a confirmed discard ended the session; nothing is handed back after it.
    @State private var finished = false
    /// What the caller held when the draft was seeded; a later change there is not overwritten silently.
    @State private var baseHTML = ""
    @State private var basePlain = ""
    @State private var outsideChange = false
    /// The image the inspector opened for, so its changes land on that image only.
    @State private var inspectingTag: EmailInspectedTag?
    @State private var draftHTML = ""
    @State private var draftPlain = ""
    @State private var draftCode = false
    @State private var follows = true
    @State private var mode: EmailEditorMode = .visual
    @State private var seeded = false
    @State private var seed: EmailHTMLReadResult?
    @State private var seedRevision = 0
    @State private var acceptedLosses = false
    @State private var rich = EmailRichTextController()
    @State private var source = EmailSourceController()
    @State private var plainSource = EmailSourceController()
    @State private var previewHeight: CGFloat = 200
    @State private var confirmDiscard = false
    @State private var confirmLossy = false
    @State private var confirmRegenerate = false
    @State private var linking = false
    @State private var picking = false
    @State private var aiPassage: EmailAIPassage?
    /// The revision right after an AI edit landed, while Undo can still take exactly that edit back.
    @State private var aiUndo: Int?
    @State private var pendingBlock: EmailEditorPendingBlock?
    /// The block sheet whose result was already placed, so a second answer from it is ignored.
    @State private var placedBlock: UUID?
    @State private var editorNotice: String?

    private var dirty: Bool {
        seeded && (draftHTML != html || draftPlain != plain || (code != nil && draftCode != code?.wrappedValue))
    }

    private var unit: EmailLimitUnit { kind.limitUnit }
    private var htmlCount: Int { unit.count(draftHTML) }
    private var plainCount: Int { unit.count(draftPlain) }
    private var overLimit: Bool {
        (htmlLimit.map { htmlCount > $0 } ?? false) || (plainLimit.map { plainCount > $0 } ?? false)
    }

    private var libraryAllowed: Bool { showLibrary && EmailImageAccess.canView(env.session) }

    /// The gate /generation applies, read live so a role change takes the controls away at once.
    private var aiPermitted: Bool { env.session.canAct(.manageCampaigns) && env.session.can(.useAI) }
    private var visualEditable: Bool { isEditable && mode == .visual && (seed?.losses.isEmpty == true || acceptedLosses) }
    private var aiAvailable: Bool { ai != nil && aiPermitted && visualEditable }
    /// A plain-only body starts its HTML from the plain text first, or a block would become the whole HTML.
    private var blocksAvailable: Bool {
        blocks != nil && isEditable && aiPermitted
            && (!draftHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// The plain part as sent, or text read from the HTML when there is none.
    private var previewText: String {
        let plainText = draftPlain.trimmingCharacters(in: .whitespacesAndNewlines)
        return plainText.isEmpty ? toPlain(draftHTML) : plainText
    }

    private var modes: [EmailEditorMode] { allowsSource ? EmailEditorMode.allCases : [.visual, .plain, .preview] }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("View", selection: Binding(get: { mode }, set: { switchMode(to: $0) })) {
                    ForEach(modes) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                notices
                Divider()
                editor
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color(uiColor: .systemBackground))
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isEditable ? "Cancel" : "Close") { requestClose() }
                }
                if isEditable {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { commit() }
                    }
                }
            }
            .confirmationDialog("Discard your changes to this \(kind.noun)?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard changes", role: .destructive) {
                    finished = true
                    dismiss()
                }
                Button("Keep editing", role: .cancel) {}
            }
            .confirmationDialog("Edit the formatted view anyway?", isPresented: $confirmLossy, titleVisibility: .visible) {
                Button("Edit and rewrite the HTML") { acceptedLosses = true }
                Button("Keep the HTML as written", role: .cancel) {}
            } message: {
                Text("The first edit here rewrites the HTML:\n" + (seed?.losses ?? []).map { "• " + $0 }.joined(separator: "\n")
                     + "\nNothing changes until you edit, and Cancel keeps the original.")
            }
            .confirmationDialog("Replace the plain-text version?", isPresented: $confirmRegenerate, titleVisibility: .visible) {
                Button("Replace with generated text", role: .destructive) {
                    follows = true
                    draftPlain = toPlain(draftHTML)
                }
                Button("Keep my plain text", role: .cancel) {}
            } message: {
                Text("The plain text you wrote is replaced with text generated from the HTML, and kept in step with it from now on.")
            }
            .emailLinkPrompt(isPresented: $linking, controller: rich)
            .sheet(isPresented: $picking) {
                EmailImageLibrarySheet { image, alt in
                    switch mode {
                    case .visual: rich.insertImage(url: image.url, alt: alt)
                    case .source: source.insert(EmailImageMarkup.tag(url: image.url, alt: alt))
                    case .plain, .preview: break
                    }
                }
            }
            .sheet(item: $inspectingTag) { inspected in
                EmailImageInspector(tag: inspected.tag, onApply: { rich.updateSelectedImage($0, expected: inspected.tag) },
                                    onRemove: { rich.removeSelectedAtom(expected: inspected.tag) })
            }
            .sheet(item: $aiPassage) { passage in
                EmailAIAssistSheet(passage: passage, mergeFields: ai?.mergeFields ?? false,
                                   isCurrent: { rich.isCurrent(passage.anchor) },
                                   apply: { applyAI(passage, $0) })
            }
            .sheet(item: $pendingBlock) { pending in
                if let blocks {
                    blocks.sheet(pending.request) { raw in finishBlock(pending, raw) }
                }
            }
        }
        .interactiveDismissDisabled(dirty)
        .onAppear(perform: seedDraft)
        .onDisappear {
            // Torn down from outside with edits nobody confirmed or discarded: hand them back once.
            guard !finished, dirty, isEditable, let onInterrupted else { return }
            finished = true
            onInterrupted(draftPlain, draftHTML)
        }
        .onChange(of: html) { callerChanged() }
        .onChange(of: plain) { callerChanged() }
        .onChange(of: libraryAllowed) { _, allowed in if !allowed { picking = false } }
        // A role change closes the writer and any block sheet; their answers are never placed.
        .onChange(of: aiPermitted) { _, allowed in
            if !allowed {
                aiPassage = nil
                pendingBlock = nil
            }
        }
        .onChange(of: draftHTML) { if let aiUndo, rich.revision != aiUndo { self.aiUndo = nil } }
    }

    // MARK: Sections

    @ViewBuilder
    private var notices: some View {
        VStack(alignment: .leading, spacing: 6) {
            if outsideChange, isEditable {
                EmailEditorNotice(symbol: "arrow.triangle.2.circlepath", tone: .warning,
                                  text: "This \(kind.noun) changed outside the editor. Done replaces it with your version.",
                                  action: ("Load the new version", { reloadFromCaller() }))
            }
            if mode == .visual, let seed {
                if !seed.losses.isEmpty, !acceptedLosses, isEditable {
                    EmailEditorNotice(symbol: "exclamationmark.triangle", tone: .warning,
                                      text: "Some of this HTML can't be edited here without rewriting it. It is shown read-only.",
                                      action: ("Edit anyway", { confirmLossy = true }))
                } else if seed.hasLayout || seed.atoms.contains(where: { $0 != .image && $0 != .aiBlock }) {
                    EmailEditorNotice(symbol: "info.circle", tone: .info,
                                      text: "Layout, styles and code are kept exactly as written. Edit the words here, or the markup in HTML.",
                                      action: nil)
                }
                if draftHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !draftPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, isEditable {
                    EmailEditorNotice(symbol: "text.alignleft", tone: .info,
                                      text: "There is only a plain-text version.",
                                      action: ("Start from it", { startFromPlain() }))
                }
            }
            if aiUndo != nil, mode == .visual {
                EmailEditorNotice(symbol: "wand.and.stars", tone: .info, text: "The AI text is in the \(kind.noun). Read it over before you save.",
                                  action: ("Undo", { undoAI() }))
            }
            if let editorNotice {
                EmailEditorNotice(symbol: "info.circle", tone: .warning, text: editorNotice, action: ("OK", { self.editorNotice = nil }))
            }
            if mode == .source, isEditable {
                EmailEditorNotice(symbol: "chevron.left.forwardslash.chevron.right", tone: .info,
                                  text: "Sent exactly as written. Scripts never run and remote content isn't loaded in Preview.", action: nil)
            }
            if mode == .plain {
                Toggle(isOn: Binding(get: { follows }, set: { setFollows($0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Generate from the HTML").font(.system(size: 14, weight: .medium))
                        Text(follows ? "Kept in step with every HTML edit." : "Edited on its own; HTML edits leave it alone.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
                .tint(WTheme.accent)
                .disabled(!isEditable)
            }
            if mode == .preview {
                EmailEditorNotice(symbol: "eye.slash", tone: .info,
                                  text: "Images and remote styles aren't loaded here, so nothing is fetched while you check it.", action: nil)
            }
            limits
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var limits: some View {
        let showHTML = htmlLimit.map { htmlCount > $0 * 9 / 10 } ?? false
        let showPlain = plainLimit.map { plainCount > $0 * 9 / 10 } ?? false
        if showHTML || showPlain {
            HStack(spacing: 12) {
                if let htmlLimit, showHTML { counter("HTML", htmlCount, htmlLimit) }
                if let plainLimit, showPlain { counter("Plain", plainCount, plainLimit) }
            }
        }
        if overLimit, isEditable {
            EmailEditorNotice(symbol: "exclamationmark.triangle", tone: .warning, text: overLimitMessage, action: nil)
        }
    }

    /// Done still keeps the text; the screen it returns to refuses to save or send it until it fits.
    private var overLimitMessage: String {
        let htmlOver = htmlLimit.map { htmlCount > $0 } ?? false
        let limit = (htmlOver ? htmlLimit : plainLimit) ?? 0
        let size = unit == .bytes ? "\(ComposerBody.kilobytes(limit)) KB" : "\(limit.formatted()) characters"
        return "\(htmlOver ? "The HTML" : "The plain-text version") is over the \(size) this \(kind.noun) can hold. "
            + "Done keeps your text, but it can't be saved or sent until it's shorter."
    }

    private func counter(_ label: String, _ count: Int, _ limit: Int) -> some View {
        Text("\(label) \(unit.label(count, of: limit))")
            .font(.system(size: 12, weight: .medium)).monospacedDigit()
            .foregroundStyle(count > limit ? Color.red : Color.secondary)
            .accessibilityLabel("\(label), \(unit.spoken(count, of: limit))")
    }

    @ViewBuilder
    private var editor: some View {
        switch mode {
        case .visual:
            if let seed {
                EmailRichTextView(
                    initial: seed.text, controller: rich,
                    editable: isEditable && (seed.losses.isEmpty || acceptedLosses),
                    onChange: { next in
                        draftHTML = next
                        draftCode = false
                        if follows { draftPlain = toPlain(next) }
                    },
                    onLinkRequest: { linking = true },
                    onAIRequest: aiAvailable ? { openAI() } : nil
                )
                .id(seedRevision)
            }
        case .source:
            EmailSourceTextView(text: Binding(get: { draftHTML }, set: { next in
                draftHTML = next
                if follows { draftPlain = toPlain(next) }
            }), controller: source, source: true, editable: isEditable)
        case .plain:
            EmailSourceTextView(text: $draftPlain, controller: plainSource, source: false, editable: isEditable && !follows)
        case .preview:
            ScrollView {
                if draftHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, draftPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Nothing to preview yet.").font(.system(size: 14)).foregroundStyle(.secondary).padding(24)
                } else {
                    UniboxWebView(html: draftHTML.isEmpty ? nil : draftHTML, plain: draftPlain, height: $previewHeight, isPreview: true)
                        .frame(height: max(previewHeight, 80))
                        .padding(16)
                        .accessibilityHidden(true)
                    // The same message as text, for VoiceOver and for checking what plain-text readers get.
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Text version").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        Text(previewText.isEmpty ? "No text" : previewText)
                            .font(.system(size: 14))
                            .foregroundStyle(WTheme.inkSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 24)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        if isEditable {
            switch mode {
            case .visual where seed?.losses.isEmpty == true || acceptedLosses:
                EmailFormatBar(controller: rich, insertions: insertions, showLibrary: libraryAllowed, compact: false,
                               onLink: { linking = true }, onImage: { picking = true }, onImageEdit: { inspectingTag = rich.selectedImageTag.map(EmailInspectedTag.init) },
                               onAI: aiAvailable ? { openAI() } : nil,
                               block: blocksAvailable ? blocks.map { ($0.title, $0.symbol) } : nil,
                               onBlock: { openBlock(source: false) }, onBlockEdit: { editBlock() })
            case .source where !insertions.isEmpty || libraryAllowed || blocksAvailable:
                EmailInsertBar(insertions: insertions, showLibrary: libraryAllowed, onInsert: { source.insert($0) }, onImage: { picking = true },
                               block: blocksAvailable ? blocks.map { ($0.title, $0.symbol) } : nil, onBlock: { openBlock(source: true) })
            case .plain where !follows && !insertions.isEmpty:
                EmailInsertBar(insertions: insertions, showLibrary: false, onInsert: { plainSource.insert($0) }, onImage: {})
            default:
                EmptyView()
            }
        }
    }

    // MARK: Actions

    private func seedDraft() {
        guard !seeded else { return }
        baseHTML = html
        basePlain = plain
        draftHTML = html
        draftPlain = plain
        draftCode = code?.wrappedValue ?? false
        let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        follows = trimmed.isEmpty || toPlain(html) == trimmed
        rich.defaultLeaf = kind.defaultLeaf
        seed = EmailHTMLReader.read(html)
        mode = draftCode && allowsSource ? .source : .visual
        seeded = true
    }

    private func switchMode(to next: EmailEditorMode) {
        guard next != mode else { return }
        // The formatted view is rebuilt from the draft each time, so it always shows the latest edits.
        if next == .visual { reseed() }
        if isEditable, code != nil {
            if next == .source { draftCode = true }
            if next == .visual { draftCode = false }
        }
        mode = next
    }

    /// Reads the draft HTML into the formatted view again, after a source edit.
    private func reseed() {
        let result = EmailHTMLReader.read(draftHTML)
        // An acceptance covers the HTML it was given for; new losses ask again.
        if result.losses != seed?.losses { acceptedLosses = false }
        seed = result
        seedRevision += 1
    }

    private func startFromPlain() {
        draftHTML = EmailPlainText.html(from: draftPlain, leaf: kind.defaultLeaf)
        if follows { draftPlain = toPlain(draftHTML) }
        reseed()
    }

    private func setFollows(_ on: Bool) {
        guard on != follows else { return }
        if !on { follows = false; return }
        let generated = toPlain(draftHTML)
        if draftPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftPlain == generated {
            follows = true
            draftPlain = generated
        } else {
            confirmRegenerate = true
        }
    }

    /// The caller replaced the body: follow it if unedited, otherwise say so and keep the member's edits.
    private func callerChanged() {
        guard seeded, html != baseHTML || plain != basePlain else { return }
        let edited = draftHTML != baseHTML || draftPlain != basePlain
        if edited, isEditable {
            outsideChange = true
        } else {
            reloadFromCaller()
        }
    }

    private func reloadFromCaller() {
        outsideChange = false
        seeded = false
        seedDraft()
        seedRevision += 1
    }

    private func requestClose() {
        if dirty, isEditable {
            confirmDiscard = true
        } else {
            finished = true
            dismiss()
        }
    }

    /// Writes back even over a limit so nothing is lost; the caller's save or send refuses it.
    private func commit() {
        finished = true
        if html != draftHTML { html = draftHTML }
        if plain != draftPlain { plain = draftPlain }
        if let code, code.wrappedValue != draftCode { code.wrappedValue = draftCode }
        dismiss()
    }

    // MARK: AI and blocks

    /// Freezes the selection or caret and opens the writer; nothing is sent until the member runs it there.
    private func openAI() {
        guard aiAvailable, aiPassage == nil, pendingBlock == nil else { return }
        switch rich.capturePassage() {
        case let .success(passage): aiPassage = passage
        case let .failure(refusal): editorNotice = refusal.message
        }
    }

    private func applyAI(_ passage: EmailAIPassage, _ proposal: EmailAIProposal) -> Bool {
        guard aiAvailable, let revision = rich.applyAI(passage, text: proposal.text) else { return false }
        aiUndo = revision
        editorNotice = nil
        return true
    }

    private func undoAI() {
        guard let revision = aiUndo else { return }
        aiUndo = nil
        if !rich.undoAI(at: revision) { editorNotice = "The text changed after the AI edit, so use Undo from the keyboard or shake to step back." }
    }

    private func openBlock(source inSource: Bool) {
        guard blocksAvailable, pendingBlock == nil, aiPassage == nil else { return }
        if inSource {
            pendingBlock = EmailEditorPendingBlock(request: EmailEditorBlockRequest(existing: nil, before: "", after: ""), target: .source)
            return
        }
        guard visualEditable, let anchor = rich.anchor() else { return }
        let around = rich.surroundings(of: anchor)
        pendingBlock = EmailEditorPendingBlock(request: EmailEditorBlockRequest(existing: nil, before: around.before, after: around.after),
                                               target: .visual(anchor))
    }

    private func editBlock() {
        guard blocksAvailable, visualEditable, pendingBlock == nil, let raw = rich.selectedBlock, let anchor = rich.anchor() else { return }
        let around = rich.surroundings(of: anchor)
        pendingBlock = EmailEditorPendingBlock(request: EmailEditorBlockRequest(existing: raw, before: around.before, after: around.after),
                                               target: .replace(anchor, expected: raw))
    }

    /// The block sheet finished: place its element exactly once, where it was asked for, or say why not.
    private func finishBlock(_ pending: EmailEditorPendingBlock, _ raw: String?) {
        guard let raw, placedBlock != pending.id, blocksAvailable else { return }
        placedBlock = pending.id
        switch pending.target {
        case let .visual(anchor):
            guard mode == .visual, rich.insertBlock(raw, at: anchor) else {
                editorNotice = "The \(kind.noun) changed while the block was open, so it wasn't placed. Nothing was added."
                return
            }
            addPlainToken(for: raw)
        case let .replace(anchor, expected):
            if mode != .visual || !rich.replaceBlock(raw, expected: expected, at: anchor) {
                editorNotice = "The \(kind.noun) changed while the block was open, so it wasn't updated."
            }
        case .source:
            guard mode == .source, EmailMarkupAtom.opensAIBlock(raw) else {
                editorNotice = "The view changed while the block was open, so it wasn't placed. Nothing was added."
                return
            }
            source.insert(raw)
            addPlainToken(for: raw)
        }
    }

    /// A separately written plain version gains the block's marker at its end, so the plain part writes it too.
    private func addPlainToken(for raw: String) {
        guard !follows, !draftPlain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let token = blocks?.plainToken(raw), !draftPlain.contains(token) else { return }
        draftPlain += "\n\n" + token
        editorNotice = "The block's marker was added to the end of your separate plain-text version. Move it in Plain text if it belongs elsewhere."
    }
}

// MARK: - Bars

/// Formatting controls for the formatted view, sized for touch.
private struct EmailFormatBar: View {
    let controller: EmailRichTextController
    let insertions: [EmailEditorInsertion]
    let showLibrary: Bool
    let compact: Bool
    let onLink: () -> Void
    let onImage: () -> Void
    let onImageEdit: () -> Void
    var onAI: (() -> Void)? = nil
    /// The title and symbol of the caller's block, when it may insert one.
    var block: (String, String)? = nil
    var onBlock: () -> Void = {}
    var onBlockEdit: () -> Void = {}

    @Environment(AppEnvironment.self) private var env

    private var state: EmailFormatState { controller.state }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                markButton(.bold, "bold", "Bold")
                markButton(.italic, "italic", "Italic")
                markButton(.underline, "underline", "Underline")
                if !compact { markButton(.strike, "strikethrough", "Strikethrough") }
                separator
                Menu {
                    ForEach(EmailParagraphStyle.allCases) { style in
                        Button { controller.apply(style) } label: {
                            if state.paragraph == style { Label(style.title, systemImage: "checkmark") } else { Text(style.title) }
                        }
                    }
                    Divider()
                    Button { controller.toggleQuote() } label: {
                        Label(state.quoted ? "Remove quote" : "Quote", systemImage: "text.quote")
                    }
                } label: {
                    icon(state.paragraph.symbol, active: state.paragraph != .normal || state.quoted)
                }
                .accessibilityLabel("Paragraph style, \(state.paragraph.title)")
                barButton("link", active: state.href != nil, label: state.href == nil ? "Add link" : "Edit link", action: onLink)
                if showLibrary, EmailImageAccess.canView(env.session) {
                    barButton("photo", active: false, label: "Insert image", action: onImage)
                }
                if state.imageIndex != nil {
                    barButton("slider.horizontal.3", active: true, label: "Image settings", action: onImageEdit)
                } else if state.atomKind == .aiBlock, let block {
                    barButton("slider.horizontal.3", active: true, label: "Edit \(state.atomLabel ?? block.0)", action: onBlockEdit)
                    barButton("trash", active: false, label: "Remove \(state.atomLabel ?? block.0)") { controller.removeSelectedAtom() }
                } else if state.atomLabel != nil {
                    barButton("trash", active: false, label: "Remove \(state.atomLabel ?? "markup")") { controller.removeSelectedAtom() }
                }
                if !insertions.isEmpty || block != nil {
                    separator
                    Menu {
                        ForEach(insertions) { insertion in
                            Button { controller.insert(insertion.token) } label: {
                                Text(insertion.label)
                                Text(insertion.token)
                            }
                        }
                        if let block {
                            Divider()
                            Button(action: onBlock) { Label(block.0, systemImage: block.1) }
                        }
                    } label: {
                        icon("curlybraces", active: false)
                    }
                    .accessibilityLabel(block == nil ? "Insert field" : "Insert field or \(block?.0 ?? "block")")
                }
                if let onAI {
                    separator
                    barButton("wand.and.stars", active: false, label: "Write with AI", action: onAI)
                        .accessibilityHint("Opens the AI writer for the selection or the cursor. Nothing runs until you ask.")
                }
                if controller.isFocused, !compact {
                    separator
                    barButton("keyboard.chevron.compact.down", active: false, label: "Hide keyboard") {
                        controller.textView?.resignFirstResponder()
                    }
                }
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 48)
        .background(compact ? AnyShapeStyle(Color.clear) : AnyShapeStyle(.bar))
        .overlay(alignment: .top) { if !compact { Divider() } }
    }

    private var separator: some View {
        Rectangle().fill(Color(uiColor: .separator)).frame(width: 1, height: 22).padding(.horizontal, 4)
    }

    private func markButton(_ mark: EmailMark, _ symbol: String, _ label: String) -> some View {
        barButton(symbol, active: state.marks.contains(mark), label: label) { controller.toggle(mark) }
    }

    private func barButton(_ symbol: String, active: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(symbol, active: active) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func icon(_ symbol: String, active: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(active ? WTheme.accentDeep : WTheme.ink)
            .frame(width: 44, height: 44)
            .background(active ? WTheme.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }
}

/// Insert controls for the source and plain views.
private struct EmailInsertBar: View {
    let insertions: [EmailEditorInsertion]
    let showLibrary: Bool
    let onInsert: (String) -> Void
    let onImage: () -> Void
    var block: (String, String)? = nil
    var onBlock: () -> Void = {}

    @Environment(AppEnvironment.self) private var env

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if showLibrary, EmailImageAccess.canView(env.session) {
                    Button("Image", systemImage: "photo", action: onImage).buttonStyle(.bordered)
                }
                if let block {
                    Button(block.0, systemImage: block.1, action: onBlock).buttonStyle(.bordered)
                        .accessibilityHint("Builds the block, then places its markup at the cursor")
                }
                ForEach(insertions) { insertion in
                    Button(insertion.label) { onInsert(insertion.token) }
                        .buttonStyle(.bordered)
                        .accessibilityHint("Inserts \(insertion.token)")
                }
            }
            .font(.system(size: 14, weight: .medium))
            .controlSize(.large)
            .padding(.horizontal, 12)
        }
        .frame(height: 60)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct EmailEditorNotice: View {
    enum Tone { case info, warning }
    let symbol: String
    let tone: Tone
    let text: String
    let action: (String, () -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tone == .warning ? Color.orange : WTheme.inkTertiary)
                .padding(.top, 1)
            Text(text).font(.system(size: 12.5)).foregroundStyle(WTheme.inkSecondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let action {
                Button(action: action.1) {
                    Text(action.0).font(.system(size: 13, weight: .semibold)).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Link prompt

private struct EmailLinkPrompt: ViewModifier {
    @Binding var isPresented: Bool
    let controller: EmailRichTextController

    @State private var url = ""
    @State private var words = ""
    @State private var refused = false

    func body(content: Content) -> some View {
        content
            .alert(controller.state.href == nil ? "Add link" : "Edit link", isPresented: $isPresented) {
                TextField("https://example.com", text: $url)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if controller.state.href == nil, !controller.hasSelection {
                    TextField("Text to show", text: $words)
                }
                Button("Apply") {
                    guard let href = EmailLink.href(url) else { refused = true; return }
                    controller.link(href, title: words)
                }
                if controller.state.href != nil {
                    Button("Remove link", role: .destructive) { controller.unlink() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("A web address, email address, phone number or merge field such as {{.UnsubscribeURL}}.")
            }
            .alert("That link can't be used", isPresented: $refused) {
                Button("Try again") { isPresented = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Use an http or https address, an email address (mailto:), a phone number (tel: or sms:) or a merge field.")
            }
            .onChange(of: isPresented) { _, shown in
                guard shown else { return }
                url = controller.state.href ?? ""
                words = ""
            }
    }
}

private extension View {
    func emailLinkPrompt(isPresented: Binding<Bool>, controller: EmailRichTextController) -> some View {
        modifier(EmailLinkPrompt(isPresented: isPresented, controller: controller))
    }
}

// MARK: - Image settings

/// The image markup an inspector was opened for.
private struct EmailInspectedTag: Identifiable {
    let tag: String
    let id = UUID()
}

/// Description and size for an image in the formatted view; every other attribute stays as written.
private struct EmailImageInspector: View {
    let tag: String
    let onApply: (String) -> Void
    let onRemove: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var alt = ""
    @State private var width: Int?
    @State private var seeded = false

    private static let sizes: [(String, Int?)] = [
        ("Small", EmailImageMarkup.bodyWidth / 4), ("Medium", EmailImageMarkup.bodyWidth / 2),
        ("Full width", EmailImageMarkup.bodyWidth), ("Original size", nil),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Description", text: $alt, axis: .vertical)
                } header: {
                    Text("Description")
                } footer: {
                    Text("Shown when images are off and read by screen readers.")
                }
                Section("Size") {
                    Picker("Width", selection: $width) {
                        ForEach(Self.sizes, id: \.0) { size in
                            Text(size.1.map { "\(size.0) · \($0) px" } ?? size.0).tag(size.1)
                        }
                        if let width, !Self.sizes.contains(where: { $0.1 == width }) {
                            Text("Custom · \(width) px").tag(Optional(width))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                if let source = EmailHTMLTag.attribute("src", in: tag) {
                    Section("Address") {
                        Text(source).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Section {
                    Button("Remove image", role: .destructive) {
                        onRemove()
                        dismiss()
                    }
                }
            }
            .navigationTitle("Image")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onApply(updated())
                        dismiss()
                    }
                }
            }
            .onAppear {
                guard !seeded else { return }
                alt = EmailHTMLTag.attribute("alt", in: tag) ?? ""
                width = EmailImageMarkup.width(of: tag)
                seeded = true
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func updated() -> String {
        var out = tag
        let current = EmailHTMLTag.attribute("alt", in: tag) ?? ""
        if alt != current { out = EmailHTMLTag.setting("alt", to: alt, in: out) }
        if width != EmailImageMarkup.width(of: tag) { out = EmailImageMarkup.resized(out, width: width) }
        return out
    }
}

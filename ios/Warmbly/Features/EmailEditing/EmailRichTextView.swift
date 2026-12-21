import SwiftUI
import UIKit

// TextKit surface over EmailHTMLCodec text; renders no HTML and fetches nothing, images show as local chips.

// MARK: - Display attributes

@MainActor
enum EmailRichStyle {
    static var baseFont: UIFont { UIFont.preferredFont(forTextStyle: .body) }

    /// Derives fonts, list indents and chips from the markup in `range`. Markup attributes are untouched.
    static func restyle(_ text: NSMutableAttributedString, range: NSRange, traits: UITraitCollection) {
        guard text.length > 0 else { return }
        let range = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        guard range.length > 0 else { return }
        let base = baseFont
        text.enumerateAttributes(in: range) { attrs, run, _ in
            let blocks = (attrs[.emailBlocks] as? EmailMarkupStack)?.frames ?? []
            let inline = (attrs[.emailInline] as? EmailMarkupStack)?.frames ?? []
            var display = attributes(blocks: blocks, inline: inline, base: base)
            if let atom = attrs[.emailAtom] as? EmailMarkupAtom {
                let font = display[.font] as? UIFont ?? base
                display[.attachment] = EmailAtomChip.attachment(for: atom, font: font, traits: traits)
            }
            for key in displayKeys where display[key] == nil { text.removeAttribute(key, range: run) }
            text.addAttributes(display, range: run)
        }
    }

    static let displayKeys: [NSAttributedString.Key] = [
        .font, .underlineStyle, .strikethroughStyle, .link, .foregroundColor, .baselineOffset, .paragraphStyle, .attachment,
    ]

    /// Display attributes for typing at the caret, layered on its markup.
    static func typing(_ markup: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var out = markup
        for key in displayKeys { out[key] = nil }
        let blocks = (markup[.emailBlocks] as? EmailMarkupStack)?.frames ?? []
        let inline = (markup[.emailInline] as? EmailMarkupStack)?.frames ?? []
        out.merge(attributes(blocks: blocks, inline: inline, base: baseFont)) { _, new in new }
        out[.attachment] = nil
        out[.emailAtom] = nil
        return out
    }

    private static func attributes(blocks: [EmailMarkupFrame], inline: [EmailMarkupFrame], base: UIFont) -> [NSAttributedString.Key: Any] {
        var size = base.pointSize
        var bold = false, italic = false, mono = false, underline = false, strike = false
        var baseline: CGFloat = 0
        var color: UIColor?
        let leaf = blocks.last?.name ?? ""
        switch leaf {
        case "h1": size *= 1.45; bold = true
        case "h2": size *= 1.3; bold = true
        case "h3": size *= 1.15; bold = true
        case "h4", "h5", "h6", "th": bold = true
        case "pre": mono = true
        default: break
        }
        for frame in blocks + inline {
            let name = frame.name
            if EmailHTMLElements.bold.contains(name) { bold = true }
            if EmailHTMLElements.italic.contains(name) { italic = true }
            if EmailHTMLElements.underline.contains(name) { underline = true }
            if EmailHTMLElements.strike.contains(name) { strike = true }
            if EmailHTMLElements.mono.contains(name) { mono = true }
            if name == "small" { size *= 0.85 }
            if name == "big" { size *= 1.15 }
            if name == "sup" { size *= 0.75; baseline = size * 0.4 }
            if name == "sub" { size *= 0.75; baseline = -size * 0.2 }
            if let style = EmailHTMLTag.attribute("style", in: frame.open)?.lowercased() {
                if let weight = EmailHTMLTag.styleValue("font-weight", in: style), weight == "bold" || weight == "bolder" || (Int(weight) ?? 0) >= 600 { bold = true }
                if EmailHTMLTag.styleValue("font-style", in: style) == "italic" { italic = true }
                if let decoration = EmailHTMLTag.styleValue("text-decoration", in: style) {
                    if decoration.contains("underline") { underline = true }
                    if decoration.contains("line-through") { strike = true }
                }
                if let value = EmailHTMLTag.styleValue("color", in: style), let parsed = hexColor(value) { color = parsed }
            }
            if name == "font", let value = EmailHTMLTag.attribute("color", in: frame.open), let parsed = hexColor(value) { color = parsed }
        }
        var font = mono ? UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular)
            : UIFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        if italic, let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            font = UIFont(descriptor: descriptor, size: size)
        }

        var out: [NSAttributedString.Key: Any] = [.font: font]
        if underline { out[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if strike { out[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if baseline != 0 { out[.baselineOffset] = baseline }
        if let href = inline.last(where: { $0.name == "a" })?.href, !href.isEmpty { out[.link] = href }
        let quoted = blocks.contains { $0.name == "blockquote" }
        if let color { out[.foregroundColor] = color } else { out[.foregroundColor] = quoted ? UIColor.secondaryLabel : UIColor.label }

        let paragraph = NSMutableParagraphStyle()
        let lists = blocks.filter { $0.name == "ul" || $0.name == "ol" }
        let quotes = blocks.filter { $0.name == "blockquote" }.count
        let indent = CGFloat(lists.count) * 24 + CGFloat(quotes) * 14
        paragraph.firstLineHeadIndent = indent
        paragraph.headIndent = indent
        if leaf == "li" {
            paragraph.textLists = lists.map { NSTextList(markerFormat: $0.name == "ol" ? .decimal : .disc, options: 0) }
        }
        paragraph.paragraphSpacing = leaf == "p" || EmailHTMLElements.headings.contains(leaf) ? 8 : 2
        out[.paragraphStyle] = paragraph
        return out
    }

    private static func hexColor(_ raw: String) -> UIColor? {
        var hex = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard hex.hasPrefix("#") else { return nil }
        hex.removeFirst()
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        return UIColor(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}

// MARK: - Chips for markup without words

@MainActor
enum EmailAtomChip {
    private static var cache: [String: UIImage] = [:]

    static func attachment(for atom: EmailMarkupAtom, font: UIFont, traits: UITraitCollection) -> NSTextAttachment {
        let image = chip(label: atom.label, symbol: symbol(atom.kind), font: font, traits: traits)
        let attachment = NSTextAttachment(image: image)
        attachment.bounds = CGRect(x: 0, y: (font.capHeight - image.size.height) / 2, width: image.size.width, height: image.size.height)
        return attachment
    }

    static func symbol(_ kind: EmailMarkupAtom.Kind) -> String {
        switch kind {
        case .image: "photo"
        case .comment: "text.bubble"
        case .style: "paintbrush"
        case .script: "curlybraces"
        case .rule: "minus"
        case .document: "doc.text"
        case .aiBlock: "sparkles"
        case .embedded, .other: "chevron.left.forwardslash.chevron.right"
        }
    }

    private static func chip(label: String, symbol: String, font: UIFont, traits: UITraitCollection) -> UIImage {
        let text = label.count > 32 ? String(label.prefix(31)) + "…" : label
        let key = "\(symbol)|\(text)|\(font.pointSize)|\(traits.userInterfaceStyle.rawValue)"
        if let cached = cache[key] { return cached }
        let labelFont = UIFont.systemFont(ofSize: max(11, font.pointSize * 0.78), weight: .medium)
        let ink = UIColor.secondaryLabel.resolvedColor(with: traits)
        let fill = UIColor.tertiarySystemFill.resolvedColor(with: traits)
        let config = UIImage.SymbolConfiguration(font: labelFont)
        let icon = UIImage(systemName: symbol, withConfiguration: config)?.withTintColor(ink, renderingMode: .alwaysOriginal)
        let textSize = (text as NSString).size(withAttributes: [.font: labelFont])
        let iconWidth = icon?.size.width ?? 0
        let size = CGSize(width: ceil(8 + iconWidth + 5 + textSize.width + 9), height: ceil(max(textSize.height, icon?.size.height ?? 0) + 8))
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            fill.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6).fill()
            icon?.draw(at: CGPoint(x: 8, y: (size.height - (icon?.size.height ?? 0)) / 2))
            (text as NSString).draw(at: CGPoint(x: 8 + iconWidth + 5, y: (size.height - textSize.height) / 2),
                                    withAttributes: [.font: labelFont, .foregroundColor: ink])
        }
        if cache.count > 200 { cache.removeAll() }
        cache[key] = image
        return image
    }
}

// MARK: - Controller

/// The visual editor's commands and what the format bar shows. One per editor.
@MainActor @Observable
final class EmailRichTextController {
    private(set) var state = EmailFormatState()
    private(set) var isFocused = false

    @ObservationIgnored weak var textView: UITextView?
    @ObservationIgnored var defaultLeaf = "div"
    @ObservationIgnored var onChange: ((String) -> Void)?
    @ObservationIgnored private(set) var lastEdit = NSRange(location: 0, length: 0)
    @ObservationIgnored private var cachedEmptyTyping: [NSAttributedString.Key: Any]?
    /// Counts every change to the text, so an edit chosen earlier can tell the text moved on.
    @ObservationIgnored private(set) var revision = 0

    /// Markup for the first words typed into an empty editor: one paragraph of the default block.
    var emptyTyping: [NSAttributedString.Key: Any] {
        if let cachedEmptyTyping { return cachedEmptyTyping }
        let typing: [NSAttributedString.Key: Any] = [
            .emailBlocks: EmailMarkupStack([.make(defaultLeaf)]), .emailInline: EmailMarkupStack.empty,
        ]
        cachedEmptyTyping = typing
        return typing
    }

    var hasSelection: Bool { (textView?.selectedRange.length ?? 0) > 0 }

    var selectedText: String {
        guard let textView, textView.selectedRange.length > 0 else { return "" }
        return (textView.text as NSString).substring(with: textView.selectedRange)
            .replacingOccurrences(of: "\u{FFFC}", with: "")
    }

    var selectedImageTag: String? {
        guard let index = state.imageIndex, let textView, index < textView.textStorage.length else { return nil }
        return (textView.textStorage.attribute(.emailAtom, at: index, effectiveRange: nil) as? EmailMarkupAtom)?.raw
    }

    func focus() { textView?.becomeFirstResponder() }

    func toggle(_ mark: EmailMark) {
        guard let textView, textView.isEditable else { return }
        if textView.selectedRange.length == 0 {
            textView.typingAttributes = EmailRichStyle.typing(EmailRichEditing.toggled(mark, typing: textView.typingAttributes))
            refreshState()
            return
        }
        perform { text, selection in
            EmailRichEditing.toggle(mark, in: text, range: selection)
            return selection
        }
    }

    func apply(_ style: EmailParagraphStyle) {
        perform { [defaultLeaf] text, selection in
            EmailRichEditing.apply(style, defaultLeaf: defaultLeaf, in: text, range: selection)
            return selection
        }
    }

    func toggleQuote() {
        perform { text, selection in
            EmailRichEditing.toggleQuote(in: text, range: selection)
            return selection
        }
    }

    /// Links the selection, edits the link at the caret, or inserts `title` as a new link.
    func link(_ href: String, title: String) {
        perform { text, selection in
            let probe = selection.length > 0 ? selection.location : selection.location - 1
            if selection.length == 0, probe >= 0, let existing = EmailRichEditing.link(in: text, at: probe) {
                EmailRichEditing.retarget(existing.frame, to: href, in: text, range: existing.range)
                return selection
            }
            if selection.length > 0 {
                EmailRichEditing.setLink(href, in: text, range: selection)
                return selection
            }
            let words = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? href : title
            var attrs = EmailRichEditing.typingAttributes(in: text, at: selection.location, fallback: self.emptyTyping)
            let stack = ((attrs[.emailInline] as? EmailMarkupStack)?.frames ?? []).filter { $0.name != "a" } + [EmailLink.frame(href)]
            attrs[.emailInline] = EmailMarkupStack(stack)
            text.replaceCharacters(in: selection, with: NSAttributedString(string: words, attributes: attrs))
            return NSRange(location: selection.location + (words as NSString).length, length: 0)
        }
    }

    func unlink() {
        perform { text, selection in
            let probe = selection.length > 0 ? selection.location : selection.location - 1
            if selection.length == 0, probe >= 0, let existing = EmailRichEditing.link(in: text, at: probe) {
                EmailRichEditing.removeLinks(in: text, range: existing.range)
            } else {
                EmailRichEditing.removeLinks(in: text, range: selection)
            }
            return selection
        }
    }

    /// Inserts words (a merge field, say) at the caret with the formatting around it.
    func insert(_ words: String) {
        perform { text, selection in
            let attrs = EmailRichEditing.typingAttributes(in: text, at: selection.location, fallback: self.emptyTyping)
            let clean = words.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\u{FFFC}", with: "")
            text.replaceCharacters(in: selection, with: NSAttributedString(string: clean, attributes: attrs))
            return NSRange(location: selection.location + (clean as NSString).length, length: 0)
        }
    }

    func insertImage(url: String, alt: String) {
        let raw = EmailImageMarkup.tag(url: url, alt: alt)
        let atom = EmailMarkupAtom(raw: raw, kind: .image, label: alt.isEmpty ? "Image" : alt)
        perform { text, selection in
            let attrs = EmailRichEditing.typingAttributes(in: text, at: selection.location, fallback: self.emptyTyping)
            return EmailRichEditing.insertAtom(atom, in: text, selection: selection, typing: attrs)
        }
    }

    /// Rewrites the image at the caret; with `expected`, only while it's still that image.
    func updateSelectedImage(_ raw: String, expected: String? = nil) {
        perform { text, selection in
            guard let index = Self.atomIndex(in: text, selection: selection),
                  let atom = text.attribute(.emailAtom, at: index, effectiveRange: nil) as? EmailMarkupAtom,
                  atom.kind == .image, expected == nil || atom.raw == expected else { return selection }
            EmailRichEditing.replaceAtom(at: index, with: raw, in: text)
            return selection
        }
    }

    /// Removes the atom at the caret, read from the live text; nothing else is ever deleted.
    func removeSelectedAtom(expected: String? = nil) {
        perform { text, selection in
            guard let index = Self.atomIndex(in: text, selection: selection),
                  let atom = text.attribute(.emailAtom, at: index, effectiveRange: nil) as? EmailMarkupAtom,
                  expected == nil || atom.raw == expected else { return selection }
            text.deleteCharacters(in: NSRange(location: index, length: 1))
            return NSRange(location: index, length: 0)
        }
    }

    /// The atom the selection covers or the caret follows, checked against the text as it is now.
    private static func atomIndex(in text: NSAttributedString, selection: NSRange) -> Int? {
        guard selection.length <= 1 else { return nil }
        let probe = selection.length > 0 ? selection.location : selection.location - 1
        guard probe >= 0, probe < text.length,
              (text.string as NSString).character(at: probe) == 0xFFFC,
              text.attribute(.emailAtom, at: probe, effectiveRange: nil) is EmailMarkupAtom else { return nil }
        return probe
    }

    /// Pastes HTML via this editor's parser (nothing fetched or run), dropping wordless markup and refused links; false falls back to plain text.
    func pasteHTML(_ html: String) -> Bool {
        guard let textView, textView.isEditable, html.utf8.count <= 512_000 else { return false }
        let pasted = NSMutableAttributedString(attributedString: EmailHTMLReader.read(html).text)
        pasted.enumerateAttribute(.emailAtom, in: NSRange(location: 0, length: pasted.length), options: .reverse) { value, range, _ in
            if value != nil { pasted.deleteCharacters(in: range) }
        }
        pasted.enumerateAttribute(.emailInline, in: NSRange(location: 0, length: pasted.length)) { value, range, _ in
            guard let stack = value as? EmailMarkupStack else { return }
            let safe = stack.frames.filter { $0.name != "a" || $0.href.flatMap(EmailLink.href) != nil }
            if safe.count != stack.frames.count { pasted.addAttribute(.emailInline, value: EmailMarkupStack(safe), range: range) }
        }
        // A copied fragment usually ends with its paragraph break; the caret's paragraph keeps its own.
        while pasted.length > 0, EmailRichEditing.isTerminator((pasted.string as NSString).character(at: pasted.length - 1)) {
            pasted.deleteCharacters(in: NSRange(location: pasted.length - 1, length: 1))
        }
        guard pasted.length > 0 else { return false }
        perform { text, selection in
            text.replaceCharacters(in: selection, with: pasted)
            return NSRange(location: selection.location + pasted.length, length: 0)
        }
        return true
    }

    // MARK: Anchored edits

    /// The selection now, for an edit that is chosen in a sheet and lands later.
    func anchor() -> EmailEditorAnchor? {
        guard let textView else { return nil }
        return EmailEditorAnchor(view: ObjectIdentifier(textView), revision: revision, range: textView.selectedRange)
    }

    /// The same editable text view, with no change since the anchor was taken.
    func isCurrent(_ anchor: EmailEditorAnchor) -> Bool {
        guard let textView, textView.isEditable, ObjectIdentifier(textView) == anchor.view, revision == anchor.revision else { return false }
        return NSMaxRange(anchor.range) <= textView.textStorage.length
    }

    /// Freezes the selection (or caret) for the AI writer.
    func capturePassage() -> Result<EmailAIPassage, EmailAIRefusal> {
        guard let textView, let anchor = anchor() else { return .failure(EmailAIRefusal(message: "The editor isn't ready yet.")) }
        return EmailAIPassages.capture(textView.textStorage, selection: anchor.range, anchorView: anchor.view, revision: anchor.revision,
                                       fallbackTyping: emptyTyping, defaultLeaf: defaultLeaf)
    }

    /// Replaces exactly the reviewed range with the answer, as one undo step. Returns the revision after it, or nil when stale.
    func applyAI(_ passage: EmailAIPassage, text: NSAttributedString) -> Int? {
        guard isCurrent(passage.anchor), text.length > 0 else { return nil }
        let range = passage.anchor.range
        perform(actionName: passage.intent == .rewrite ? "AI Rewrite" : "AI Writing") { storage, _ in
            storage.replaceCharacters(in: range, with: text)
            return passage.intent == .rewrite ? NSRange(location: range.location, length: text.length)
                : NSRange(location: range.location + text.length, length: 0)
        }
        return revision
    }

    /// Undoes the AI edit only while it is still the last change.
    func undoAI(at revision: Int) -> Bool {
        guard self.revision == revision, let undo = textView?.undoManager, undo.canUndo else { return false }
        undo.undo()
        return true
    }

    /// Plain text either side of the anchor, other AI blocks blanked, as a block's instruction reads its surroundings.
    func surroundings(of anchor: EmailEditorAnchor) -> (before: String, after: String) {
        guard let textView, isCurrent(anchor) else { return ("", "") }
        let storage = textView.textStorage
        let at = NSMaxRange(anchor.range)
        func clean(_ text: String) -> String {
            text.replacingOccurrences(of: #"\[\[ai:[^\]]*\]\]"#, with: "…", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let before = clean(EmailAIPassages.plainText(storage, NSRange(location: 0, length: at)))
        let after = clean(EmailAIPassages.plainText(storage, NSRange(location: at, length: storage.length - at)))
        return (before.count > 600 ? "…" + String(before.suffix(600)) : before,
                after.count > 600 ? String(after.prefix(600)) + "…" : after)
    }

    /// Places a whole AI block element at the anchor (after a selection, never over it). False when stale or not a block.
    func insertBlock(_ raw: String, at anchor: EmailEditorAnchor) -> Bool {
        guard isCurrent(anchor), EmailMarkupAtom.opensAIBlock(raw) else { return false }
        let string = (textView?.textStorage.string ?? "") as NSString
        var at = NSMaxRange(anchor.range)
        for token in EmailAIPassages.tokenRanges(in: string as String) where at > token.location && at < NSMaxRange(token) { at = NSMaxRange(token) }
        if at > 0, at < string.length { at = NSMaxRange(string.rangeOfComposedCharacterSequence(at: at - 1)) }
        let atom = EmailMarkupAtom.aiBlock(raw)
        perform(actionName: "Insert AI Block") { text, _ in
            var typing = EmailRichEditing.typingAttributes(in: text, at: at, fallback: self.emptyTyping)
            typing[.emailInline] = EmailMarkupStack(((typing[.emailInline] as? EmailMarkupStack)?.frames ?? []).filter { $0.name != "a" })
            return EmailRichEditing.insertAtom(atom, in: text, selection: NSRange(location: at, length: 0), typing: typing)
        }
        return true
    }

    /// Rewrites the AI block the anchor points at, only while it still holds `expected`.
    func replaceBlock(_ raw: String, expected: String, at anchor: EmailEditorAnchor) -> Bool {
        guard isCurrent(anchor), EmailMarkupAtom.opensAIBlock(raw), let textView,
              let index = Self.atomIndex(in: textView.textStorage, selection: anchor.range),
              let atom = textView.textStorage.attribute(.emailAtom, at: index, effectiveRange: nil) as? EmailMarkupAtom,
              atom.kind == .aiBlock, atom.raw == expected else { return false }
        perform(actionName: "Edit AI Block") { text, selection in
            EmailRichEditing.replaceAtom(at: index, with: raw, in: text)
            return selection
        }
        return true
    }

    /// The AI block at the caret, as written.
    var selectedBlock: String? {
        guard let textView, let index = Self.atomIndex(in: textView.textStorage, selection: textView.selectedRange),
              let atom = textView.textStorage.attribute(.emailAtom, at: index, effectiveRange: nil) as? EmailMarkupAtom,
              atom.kind == .aiBlock else { return nil }
        return atom.raw
    }

    // MARK: Plumbing

    /// Runs one edit on the text with its own undo step, then restyles and reports the new HTML.
    func perform(actionName: String = "Formatting", _ edit: (NSMutableAttributedString, NSRange) -> NSRange) {
        guard let textView, textView.isEditable else { return }
        let storage = textView.textStorage
        let before = NSAttributedString(attributedString: storage)
        let beforeSelection = textView.selectedRange
        storage.beginEditing()
        let selection = edit(storage, textView.selectedRange)
        EmailRichEditing.normalize(storage, around: NSRange(location: 0, length: storage.length))
        EmailRichStyle.restyle(storage, range: NSRange(location: 0, length: storage.length), traits: textView.traitCollection)
        storage.endEditing()
        textView.selectedRange = NSRange(location: min(selection.location, storage.length),
                                         length: min(selection.length, storage.length - min(selection.location, storage.length)))
        registerUndo(restoring: before, selection: beforeSelection, name: actionName)
        updateTyping()
        changed()
    }

    private func registerUndo(restoring text: NSAttributedString, selection: NSRange, name: String) {
        guard let textView, let undo = textView.undoManager else { return }
        undo.registerUndo(withTarget: self) { controller in
            MainActor.assumeIsolated {
                guard let view = controller.textView else { return }
                let current = NSAttributedString(attributedString: view.textStorage)
                let currentSelection = view.selectedRange
                view.textStorage.setAttributedString(text)
                view.selectedRange = NSRange(location: min(selection.location, text.length), length: 0)
                controller.registerUndo(restoring: current, selection: currentSelection, name: name)
                controller.updateTyping()
                controller.changed()
            }
        }
        undo.setActionName(name)
    }

    func changed() {
        guard let textView else { return }
        revision += 1
        onChange?(EmailHTMLWriter.html(from: textView.textStorage))
        refreshState()
    }

    func updateTyping() {
        guard let textView, textView.markedTextRange == nil, textView.selectedRange.length == 0 else { return }
        let markup = EmailRichEditing.typingAttributes(in: textView.textStorage, at: textView.selectedRange.location, fallback: emptyTyping)
        textView.typingAttributes = EmailRichStyle.typing(markup)
    }

    func refreshState() {
        guard let textView else { return }
        let next = EmailRichEditing.state(of: textView.textStorage, selection: textView.selectedRange, typing: textView.typingAttributes)
        if next != state { state = next }
    }

    func noteEdit(_ range: NSRange) { lastEdit = range }

    func setFocused(_ focused: Bool) { if isFocused != focused { isFocused = focused } }
}

// MARK: - Text view

final class EmailEditingTextView: UITextView {
    var onMark: ((EmailMark) -> Void)?
    var onLink: (() -> Void)?
    /// Takes copied HTML; returns false to fall back to a plain paste.
    var onPasteHTML: ((String) -> Bool)?
    /// Opens the AI writer; nil when this editor offers none.
    var onAI: (() -> Void)?

    override func paste(_ sender: Any?) {
        let board = UIPasteboard.general
        if isEditable, let onPasteHTML, board.contains(pasteboardTypes: ["public.html"]),
           let data = board.data(forPasteboardType: "public.html"),
           let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16),
           onPasteHTML(html) {
            return
        }
        super.paste(sender)
    }

    override func toggleBoldface(_ sender: Any?) { onMark?(.bold) }
    override func toggleItalics(_ sender: Any?) { onMark?(.italic) }
    override func toggleUnderline(_ sender: Any?) { onMark?(.underline) }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(toggleBoldface(_:)) || action == #selector(toggleItalics(_:)) || action == #selector(toggleUnderline(_:)) {
            return isEditable
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override var keyCommands: [UIKeyCommand]? {
        guard isEditable else { return super.keyCommands }
        let link = UIKeyCommand(title: "Add link", action: #selector(linkCommand), input: "k", modifierFlags: .command)
        let strike = UIKeyCommand(title: "Strikethrough", action: #selector(strikeCommand), input: "x", modifierFlags: [.command, .shift])
        var commands = (super.keyCommands ?? []) + [link, strike]
        if onAI != nil, isFirstResponder {
            commands.append(UIKeyCommand(title: "Write with AI", action: #selector(aiCommand), input: "j", modifierFlags: .command))
        }
        return commands
    }

    @objc private func linkCommand() { onLink?() }
    @objc private func aiCommand() { onAI?() }
    @objc private func strikeCommand() { onMark?(.strike) }
}

/// The visual editor. `html` seeds it once; edits come back through `onChange` as HTML.
struct EmailRichTextView: UIViewRepresentable {
    let initial: NSAttributedString
    let controller: EmailRichTextController
    var editable = true
    var scrolls = true
    var minHeight: CGFloat = 140
    var onChange: (String) -> Void
    var onLinkRequest: () -> Void = {}
    /// Opens the AI writer from the edit menu or Command-J; nil offers neither.
    var onAIRequest: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeUIView(context: Context) -> EmailEditingTextView {
        let view = EmailEditingTextView(usingTextLayoutManager: true)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = EmailRichStyle.baseFont
        view.adjustsFontForContentSizeCategory = true
        view.allowsEditingTextAttributes = false
        view.isScrollEnabled = scrolls
        view.alwaysBounceVertical = scrolls
        view.keyboardDismissMode = scrolls ? .interactive : .none
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.linkTextAttributes = [.foregroundColor: UIColor.tintColor, .underlineStyle: NSUnderlineStyle.single.rawValue]
        view.dataDetectorTypes = []
        view.smartInsertDeleteType = .no
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let text = NSMutableAttributedString(attributedString: initial)
        EmailRichStyle.restyle(text, range: NSRange(location: 0, length: text.length), traits: view.traitCollection)
        view.attributedText = text
        controller.textView = view
        controller.onChange = onChange
        view.onMark = { [weak controller] mark in controller?.toggle(mark) }
        view.onPasteHTML = { [weak controller] html in controller?.pasteHTML(html) ?? false }
        view.onLink = onLinkRequest
        view.onAI = editable ? onAIRequest : nil
        view.isEditable = editable
        view.typingAttributes = EmailRichStyle.typing(
            EmailRichEditing.typingAttributes(in: view.textStorage, at: view.textStorage.length, fallback: controller.emptyTyping)
        )
        controller.refreshState()
        return view
    }

    func updateUIView(_ view: EmailEditingTextView, context: Context) {
        controller.onChange = onChange
        view.onLink = onLinkRequest
        view.onAI = editable ? onAIRequest : nil
        if view.isEditable != editable { view.isEditable = editable }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: EmailEditingTextView, context: Context) -> CGSize? {
        guard !scrolls else { return nil }
        let width = proposal.width ?? 320
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: max(minHeight, fitted.height))
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        let controller: EmailRichTextController

        init(controller: EmailRichTextController) { self.controller = controller }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard textView.markedTextRange == nil else { return true }
            if text == "\n" {
                controller.perform { [controller] storage, selection in
                    let caret = EmailRichEditing.insertParagraphBreak(in: storage, selection: selection,
                                                                      typing: textView.typingAttributes, defaultLeaf: controller.defaultLeaf)
                    return caret
                }
                // At the very end the new line has no characters yet, so its markup goes on the typing attributes.
                if textView.selectedRange.location == textView.textStorage.length, textView.textStorage.length > 0 {
                    let frames = (textView.textStorage.attribute(.emailBlocks, at: textView.textStorage.length - 1, effectiveRange: nil) as? EmailMarkupStack)?.frames ?? []
                    var markup = textView.typingAttributes
                    markup[.emailBlocks] = EmailMarkupStack(EmailRichEditing.blocksForNewParagraph(after: frames, defaultLeaf: controller.defaultLeaf))
                    markup[.emailInline] = EmailMarkupStack.empty
                    textView.typingAttributes = EmailRichStyle.typing(markup)
                }
                return false
            }
            if text.contains("\r") || text.contains("\u{FFFC}") || text.contains("\u{2029}") {
                let clean = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                    .replacingOccurrences(of: "\u{2029}", with: "\n").replacingOccurrences(of: "\u{FFFC}", with: "")
                controller.insert(clean)
                return false
            }
            controller.noteEdit(NSRange(location: range.location, length: (text as NSString).length))
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            guard textView.markedTextRange == nil else { return }
            let storage = textView.textStorage
            let edit = controller.lastEdit
            let around = NSRange(location: min(edit.location, storage.length), length: min(edit.length, max(0, storage.length - edit.location)))
            let selection = textView.selectedRange
            storage.beginEditing()
            EmailRichEditing.normalize(storage, around: around)
            let paragraphs = EmailRichEditing.paragraphs(in: storage, covering: around)
            if let first = paragraphs.first, let last = paragraphs.last {
                EmailRichStyle.restyle(storage, range: NSUnionRange(first, last), traits: textView.traitCollection)
            }
            storage.endEditing()
            textView.selectedRange = selection
            controller.changed()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            controller.updateTyping()
            controller.refreshState()
        }

        func textViewDidBeginEditing(_ textView: UITextView) { controller.setFocused(true) }
        func textViewDidEndEditing(_ textView: UITextView) { controller.setFocused(false) }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard textView.isEditable else { return UIMenu(children: suggestedActions) }
            let controller = controller
            let format = UIMenu(title: "Format", image: UIImage(systemName: "bold.italic.underline"), children: [
                UIAction(title: "Bold", image: UIImage(systemName: "bold")) { _ in controller.toggle(.bold) },
                UIAction(title: "Italic", image: UIImage(systemName: "italic")) { _ in controller.toggle(.italic) },
                UIAction(title: "Underline", image: UIImage(systemName: "underline")) { _ in controller.toggle(.underline) },
                UIAction(title: "Strikethrough", image: UIImage(systemName: "strikethrough")) { _ in controller.toggle(.strike) },
                UIAction(title: "Link…", image: UIImage(systemName: "link")) { [weak textView] _ in
                    (textView as? EmailEditingTextView)?.onLink?()
                },
            ])
            guard let editing = textView as? EmailEditingTextView, editing.onAI != nil else { return UIMenu(children: suggestedActions + [format]) }
            // Only opens the writer; nothing runs or is charged until the member asks there.
            let ai = UIAction(title: range.length > 0 ? "Edit with AI…" : "Write with AI…", image: UIImage(systemName: "wand.and.stars")) { [weak editing] _ in
                editing?.onAI?()
            }
            return UIMenu(children: suggestedActions + [format, ai])
        }

        // Links are edited, never opened, from inside the editor.
        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? { nil }
        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? { nil }
    }
}

import Foundation

// Formatting commands as markup edits around the selection; other opening tags stay as written.

enum EmailMark: CaseIterable, Sendable {
    case bold, italic, underline, strike

    var names: Set<String> {
        switch self {
        case .bold: EmailHTMLElements.bold
        case .italic: EmailHTMLElements.italic
        case .underline: EmailHTMLElements.underline
        case .strike: EmailHTMLElements.strike
        }
    }

    var tag: String {
        switch self {
        case .bold: "strong"
        case .italic: "em"
        case .underline: "u"
        case .strike: "s"
        }
    }
}

/// The paragraph look offered by the format bar.
enum EmailParagraphStyle: String, CaseIterable, Identifiable, Sendable {
    case normal, heading, subheading, bulleted, numbered

    var id: String { rawValue }

    var title: String {
        switch self {
        case .normal: "Body"
        case .heading: "Heading"
        case .subheading: "Subheading"
        case .bulleted: "Bulleted list"
        case .numbered: "Numbered list"
        }
    }

    var symbol: String {
        switch self {
        case .normal: "text.alignleft"
        case .heading: "textformat.size.larger"
        case .subheading: "textformat.size"
        case .bulleted: "list.bullet"
        case .numbered: "list.number"
        }
    }
}

/// What the format bar shows as on for the caret or selection.
struct EmailFormatState: Equatable {
    var marks: Set<EmailMark> = []
    var href: String?
    var paragraph: EmailParagraphStyle = .normal
    var quoted = false
    var imageIndex: Int?
    var atomLabel: String?
    var atomKind: EmailMarkupAtom.Kind?
}

enum EmailRichEditing {
    // MARK: Paragraphs

    /// Each paragraph touching `range`, its terminator included.
    static func paragraphs(in text: NSAttributedString, covering range: NSRange) -> [NSRange] {
        let string = text.string as NSString
        let length = string.length
        var start = min(range.location, length)
        while start > 0, !isTerminator(string.character(at: start - 1)) { start -= 1 }
        var out: [NSRange] = []
        var cursor = start
        let stop = min(NSMaxRange(range), length)
        repeat {
            var end = cursor
            while end < length, !isTerminator(string.character(at: end)) { end += 1 }
            let withTerminator = end < length ? end + 1 : end
            out.append(NSRange(location: cursor, length: withTerminator - cursor))
            cursor = withTerminator
        } while cursor < stop
        return out
    }

    static func isTerminator(_ c: unichar) -> Bool { c == 0x0A || c == 0x2029 }

    static func content(of paragraph: NSRange, in text: NSAttributedString) -> NSRange {
        let string = text.string as NSString
        guard paragraph.length > 0, isTerminator(string.character(at: NSMaxRange(paragraph) - 1)) else { return paragraph }
        return NSRange(location: paragraph.location, length: paragraph.length - 1)
    }

    static func blocks(in text: NSAttributedString, paragraph: NSRange) -> [EmailMarkupFrame] {
        let at = paragraph.length > 0 ? paragraph.location : max(0, paragraph.location - 1)
        guard at < text.length else { return [] }
        return (text.attribute(.emailBlocks, at: at, effectiveRange: nil) as? EmailMarkupStack)?.frames ?? []
    }

    static func setBlocks(_ frames: [EmailMarkupFrame], in text: NSMutableAttributedString, paragraph: NSRange) {
        guard paragraph.length > 0 else { return }
        text.addAttribute(.emailBlocks, value: EmailMarkupStack(frames), range: paragraph)
    }

    static func inline(in text: NSAttributedString, at index: Int) -> [EmailMarkupFrame] {
        guard index >= 0, index < text.length else { return [] }
        return (text.attribute(.emailInline, at: index, effectiveRange: nil) as? EmailMarkupStack)?.frames ?? []
    }

    /// Gives each paragraph near `range` its first character's markup and clears untypeable markup (an atom's source on ordinary text).
    static func normalize(_ text: NSMutableAttributedString, around range: NSRange) {
        let string = text.string as NSString
        let widened = NSRange(location: max(0, range.location - 1), length: min(text.length, NSMaxRange(range) + 1) - max(0, range.location - 1))
        for paragraph in paragraphs(in: text, covering: widened) where paragraph.length > 0 {
            let stack = text.attribute(.emailBlocks, at: paragraph.location, effectiveRange: nil) as? EmailMarkupStack ?? .empty
            text.addAttribute(.emailBlocks, value: stack, range: paragraph)
            for index in paragraph.location ..< NSMaxRange(paragraph) {
                let char = string.character(at: index)
                if char != 0xFFFC, text.attribute(.emailAtom, at: index, effectiveRange: nil) != nil {
                    text.removeAttribute(.emailAtom, range: NSRange(location: index, length: 1))
                }
                if isTerminator(char) { text.addAttribute(.emailInline, value: EmailMarkupStack.empty, range: NSRange(location: index, length: 1)) }
            }
        }
    }

    // MARK: Inline marks

    private static func runs(_ text: NSAttributedString, _ range: NSRange) -> [(NSRange, [EmailMarkupFrame])] {
        var out: [(NSRange, [EmailMarkupFrame])] = []
        let string = text.string as NSString
        text.enumerateAttribute(.emailInline, in: range) { value, run, _ in
            // Line ends carry no inline markup; split around them.
            var start = run.location
            for index in run.location ..< NSMaxRange(run) where isTerminator(string.character(at: index)) {
                if index > start { out.append((NSRange(location: start, length: index - start), (value as? EmailMarkupStack)?.frames ?? [])) }
                start = index + 1
            }
            if NSMaxRange(run) > start { out.append((NSRange(location: start, length: NSMaxRange(run) - start), (value as? EmailMarkupStack)?.frames ?? [])) }
        }
        return out
    }

    static func has(_ mark: EmailMark, in text: NSAttributedString, range: NSRange) -> Bool {
        let all = runs(text, range)
        return !all.isEmpty && all.allSatisfy { run in run.1.contains { mark.names.contains($0.name) } }
    }

    static func toggle(_ mark: EmailMark, in text: NSMutableAttributedString, range: NSRange) {
        let on = has(mark, in: text, range: range)
        let frame = EmailMarkupFrame.make(mark.tag)
        for (run, stack) in runs(text, range) {
            var next = stack
            if on {
                next.removeAll { mark.names.contains($0.name) }
            } else if !stack.contains(where: { mark.names.contains($0.name) }) {
                next.append(frame)
            }
            text.addAttribute(.emailInline, value: EmailMarkupStack(next), range: run)
        }
    }

    static func toggled(_ mark: EmailMark, typing attrs: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var out = attrs
        var stack = (attrs[.emailInline] as? EmailMarkupStack)?.frames ?? []
        if stack.contains(where: { mark.names.contains($0.name) }) {
            stack.removeAll { mark.names.contains($0.name) }
        } else {
            stack.append(.make(mark.tag))
        }
        out[.emailInline] = EmailMarkupStack(stack)
        return out
    }

    // MARK: Links

    /// The link around `index` and where it runs, by element identity.
    static func link(in text: NSAttributedString, at index: Int) -> (frame: EmailMarkupFrame, range: NSRange)? {
        guard let frame = inline(in: text, at: index).last(where: { $0.name == "a" }) else { return nil }
        var start = index, end = index + 1
        while start > 0, inline(in: text, at: start - 1).contains(where: { $0.id == frame.id }) { start -= 1 }
        while end < text.length, inline(in: text, at: end).contains(where: { $0.id == frame.id }) { end += 1 }
        return (frame, NSRange(location: start, length: end - start))
    }

    static func setLink(_ href: String, in text: NSMutableAttributedString, range: NSRange) {
        let frame = EmailLink.frame(href)
        for (run, stack) in runs(text, range) {
            var next = stack.filter { $0.name != "a" }
            next.append(frame)
            text.addAttribute(.emailInline, value: EmailMarkupStack(next), range: run)
        }
    }

    /// Points an existing link somewhere else, keeping its other attributes as written.
    static func retarget(_ frame: EmailMarkupFrame, to href: String, in text: NSMutableAttributedString, range: NSRange) {
        let updated = EmailMarkupFrame(name: "a", open: EmailHTMLTag.setting("href", to: href, in: frame.open), id: frame.id)
        replace(frame.id, with: updated, in: text, range: range)
    }

    static func removeLinks(in text: NSMutableAttributedString, range: NSRange) {
        for (run, stack) in runs(text, range) where stack.contains(where: { $0.name == "a" }) {
            text.addAttribute(.emailInline, value: EmailMarkupStack(stack.filter { $0.name != "a" }), range: run)
        }
    }

    private static func replace(_ id: Int, with frame: EmailMarkupFrame?, in text: NSMutableAttributedString, range: NSRange) {
        for (run, stack) in runs(text, range) where stack.contains(where: { $0.id == id }) {
            let next: [EmailMarkupFrame] = stack.compactMap { $0.id == id ? frame : $0 }
            text.addAttribute(.emailInline, value: EmailMarkupStack(next), range: run)
        }
    }

    // MARK: Paragraph styles

    static func paragraphStyle(of frames: [EmailMarkupFrame]) -> EmailParagraphStyle {
        guard let leaf = frames.last else { return .normal }
        if leaf.name == "li", frames.count >= 2 { return frames[frames.count - 2].name == "ol" ? .numbered : .bulleted }
        if leaf.name == "h1" || leaf.name == "h2" { return .heading }
        if EmailHTMLElements.headings.contains(leaf.name) { return .subheading }
        return .normal
    }

    /// The stack without its list item and that item's list.
    private static func leavingList(_ frames: [EmailMarkupFrame]) -> [EmailMarkupFrame] {
        guard frames.last?.name == "li" else { return frames }
        var out = Array(frames.dropLast())
        if let list = out.last, list.name == "ul" || list.name == "ol" { out.removeLast() }
        return out
    }

    private static func withLeaf(_ frames: [EmailMarkupFrame], _ tag: String) -> [EmailMarkupFrame] {
        var out = leavingList(frames)
        if let leaf = out.last, EmailHTMLElements.paragraph.contains(leaf.name) {
            out[out.count - 1] = leaf.name == tag ? leaf : leaf.renamed(tag)
        } else {
            out.append(.make(tag))
        }
        return out
    }

    static func apply(_ style: EmailParagraphStyle, defaultLeaf: String, in text: NSMutableAttributedString, range: NSRange) {
        let paragraphs = paragraphs(in: text, covering: range)
        switch style {
        case .normal, .heading, .subheading:
            let tag = style == .heading ? "h2" : style == .subheading ? "h3" : defaultLeaf
            for paragraph in paragraphs {
                let frames = blocks(in: text, paragraph: paragraph)
                // Body on a body paragraph keeps whatever block it already is (a <p>, a styled <div>).
                if style == .normal, frames.last.map({ EmailHTMLElements.paragraph.contains($0.name) && !EmailHTMLElements.headings.contains($0.name) && $0.name != "li" }) ?? false {
                    continue
                }
                setBlocks(withLeaf(frames, tag), in: text, paragraph: paragraph)
            }
        case .bulleted, .numbered:
            let listName = style == .numbered ? "ol" : "ul"
            let all = paragraphs.allSatisfy { paragraph in
                let frames = blocks(in: text, paragraph: paragraph)
                return frames.last?.name == "li" && frames.count >= 2 && frames[frames.count - 2].name == listName
            }
            if all {
                for paragraph in paragraphs {
                    setBlocks(withLeaf(blocks(in: text, paragraph: paragraph), defaultLeaf), in: text, paragraph: paragraph)
                }
                return
            }
            func base(_ frames: [EmailMarkupFrame]) -> [EmailMarkupFrame] {
                var out = leavingList(frames)
                if frames.last?.name != "li", let leaf = out.last, EmailHTMLElements.paragraph.contains(leaf.name) { out.removeLast() }
                return out
            }
            var list = EmailMarkupFrame.make(listName)
            // Continue the list just above when it is the same kind at the same depth.
            if let first = paragraphs.first, first.location > 0 {
                let previous = Self.paragraphs(in: text, covering: NSRange(location: first.location - 1, length: 0)).first
                if let previous {
                    let above = blocks(in: text, paragraph: previous)
                    let mine = base(blocks(in: text, paragraph: first))
                    if above.count >= 2, above.last?.name == "li", above[above.count - 2].name == listName,
                       above.dropLast(2).map(\.id) == mine.map(\.id) {
                        list = above[above.count - 2]
                    }
                }
            }
            for paragraph in paragraphs {
                let frames = base(blocks(in: text, paragraph: paragraph)) + [list, .make("li")]
                setBlocks(frames, in: text, paragraph: paragraph)
            }
        }
    }

    static func toggleQuote(in text: NSMutableAttributedString, range: NSRange) {
        let paragraphs = paragraphs(in: text, covering: range)
        let all = paragraphs.allSatisfy { blocks(in: text, paragraph: $0).contains { $0.name == "blockquote" } }
        let quote = EmailMarkupFrame.make("blockquote")
        for paragraph in paragraphs {
            var frames = blocks(in: text, paragraph: paragraph)
            if all {
                if let index = frames.lastIndex(where: { $0.name == "blockquote" }) { frames.remove(at: index) }
            } else if !frames.contains(where: { $0.name == "blockquote" }) {
                var at = frames.count
                if let leaf = frames.last, EmailHTMLElements.paragraph.contains(leaf.name) { at -= 1 }
                if frames.last?.name == "li", at > 0, ["ul", "ol"].contains(frames[at - 1].name) { at -= 1 }
                frames.insert(quote, at: at)
            }
            setBlocks(frames, in: text, paragraph: paragraph)
        }
    }

    // MARK: Typing

    /// Return at `selection`. Returns the caret after it; an empty list item leaves the list instead.
    static func insertParagraphBreak(in text: NSMutableAttributedString, selection: NSRange, typing: [NSAttributedString.Key: Any], defaultLeaf: String) -> NSRange {
        guard let paragraph = paragraphs(in: text, covering: NSRange(location: selection.location, length: 0)).first else {
            return selection
        }
        let frames = blocks(in: text, paragraph: paragraph)
        let body = content(of: paragraph, in: text)
        if frames.last?.name == "li", body.length == 0, selection.length == 0 {
            setBlocks(withLeaf(frames, defaultLeaf), in: text, paragraph: paragraph)
            return selection
        }
        var attrs = typing
        attrs[.emailAtom] = nil
        attrs[.emailBlocks] = EmailMarkupStack(frames)
        attrs[.emailInline] = EmailMarkupStack.empty
        text.replaceCharacters(in: selection, with: NSAttributedString(string: "\n", attributes: attrs))
        let caret = selection.location + 1
        guard let next = paragraphs(in: text, covering: NSRange(location: caret, length: 0)).first else {
            return NSRange(location: caret, length: 0)
        }
        if let leaf = frames.last, EmailHTMLElements.paragraph.contains(leaf.name) {
            var nextFrames = frames
            nextFrames[nextFrames.count - 1] = EmailHTMLElements.headings.contains(leaf.name) ? .make(defaultLeaf) : leaf.cloned()
            if next.length > 0 {
                setBlocks(nextFrames, in: text, paragraph: next)
            } else {
                // The caret sits at the very end; the new paragraph exists only once typed into.
                return NSRange(location: caret, length: 0)
            }
        }
        return NSRange(location: caret, length: 0)
    }

    /// Typing attributes for a fresh paragraph at the end of the text, after a Return there.
    static func blocksForNewParagraph(after frames: [EmailMarkupFrame], defaultLeaf: String) -> [EmailMarkupFrame] {
        guard let leaf = frames.last, EmailHTMLElements.paragraph.contains(leaf.name) else { return frames }
        var next = frames
        next[next.count - 1] = EmailHTMLElements.headings.contains(leaf.name) ? .make(defaultLeaf) : leaf.cloned()
        return next
    }

    static func insertAtom(_ atom: EmailMarkupAtom, in text: NSMutableAttributedString, selection: NSRange, typing: [NSAttributedString.Key: Any]) -> NSRange {
        var attrs = typing
        attrs[.emailAtom] = atom
        text.replaceCharacters(in: selection, with: NSAttributedString(string: "\u{FFFC}", attributes: attrs))
        return NSRange(location: selection.location + 1, length: 0)
    }

    static func replaceAtom(at index: Int, with raw: String, in text: NSMutableAttributedString) {
        guard index < text.length, let old = text.attribute(.emailAtom, at: index, effectiveRange: nil) as? EmailMarkupAtom else { return }
        let alt = EmailHTMLTag.attribute("alt", in: raw)?.trimmingCharacters(in: .whitespaces) ?? ""
        let label = old.kind == .image ? (alt.isEmpty ? "Image" : alt) : old.kind == .aiBlock ? EmailMarkupAtom.aiBlockLabel(raw) : old.label
        text.addAttribute(.emailAtom, value: EmailMarkupAtom(raw: raw, kind: old.kind, label: label), range: NSRange(location: index, length: 1))
    }

    // MARK: State

    static func state(of text: NSAttributedString, selection: NSRange, typing: [NSAttributedString.Key: Any]) -> EmailFormatState {
        var state = EmailFormatState()
        let paragraph = paragraphs(in: text, covering: NSRange(location: selection.location, length: 0)).first
        let frames = paragraph.map { blocks(in: text, paragraph: $0) } ?? ((typing[.emailBlocks] as? EmailMarkupStack)?.frames ?? [])
        state.paragraph = paragraphStyle(of: frames)
        state.quoted = frames.contains { $0.name == "blockquote" }
        if selection.length > 0 {
            for mark in EmailMark.allCases where has(mark, in: text, range: selection) { state.marks.insert(mark) }
        } else {
            let stack = (typing[.emailInline] as? EmailMarkupStack)?.frames ?? []
            for mark in EmailMark.allCases where stack.contains(where: { mark.names.contains($0.name) }) { state.marks.insert(mark) }
        }
        let probe = selection.length > 0 ? selection.location : selection.location - 1
        if probe >= 0, probe < text.length {
            state.href = link(in: text, at: probe)?.frame.href
            if let atom = text.attribute(.emailAtom, at: probe, effectiveRange: nil) as? EmailMarkupAtom,
               selection.length <= 1 {
                state.atomLabel = atom.label
                state.atomKind = atom.kind
                if atom.kind == .image { state.imageIndex = probe }
            }
        }
        return state
    }

    /// Attributes to type with at `index`: the text before it, minus a link that ends there and any atom.
    static func typingAttributes(in text: NSAttributedString, at index: Int, fallback: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        guard text.length > 0 else { return fallback }
        let probe = max(0, min(index - 1, text.length - 1))
        var attrs = text.attributes(at: probe, effectiveRange: nil)
        attrs[.emailAtom] = nil
        let string = text.string as NSString
        if index > 0, isTerminator(string.character(at: probe)) {
            // After a line end the next paragraph's own markup applies, not the one that ended.
            if index < text.length {
                attrs = text.attributes(at: index, effectiveRange: nil)
                attrs[.emailAtom] = nil
                attrs[.emailInline] = EmailMarkupStack(inline(in: text, at: index).filter { $0.name != "a" })
            } else {
                attrs[.emailInline] = EmailMarkupStack.empty
            }
            return attrs
        }
        var stack = inline(in: text, at: probe)
        if let link = stack.last(where: { $0.name == "a" }) {
            let continues = index < text.length && inline(in: text, at: index).contains { $0.id == link.id }
            if !continues { stack.removeAll { $0.id == link.id } }
        }
        attrs[.emailInline] = EmailMarkupStack(stack)
        return attrs
    }
}

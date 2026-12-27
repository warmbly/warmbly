import Foundation

// Email HTML <-> TextKit without WebKit: opening tags stay as written, wordless markup rides along as attachments.

// MARK: - Markup carried on the text

/// One element around a run of text: its tag name and its opening tag as written.
struct EmailMarkupFrame: Hashable, Sendable {
    let id: Int
    let name: String
    let open: String

    init(name: String, open: String, id: Int = EmailMarkupFrame.newID()) {
        self.id = id
        self.name = name.lowercased()
        self.open = open
    }

    static func newID() -> Int { Int.random(in: 1 ... Int.max) }

    /// A fresh element written the way this editor writes one.
    static func make(_ name: String, attributes: [(String, String)] = []) -> EmailMarkupFrame {
        EmailMarkupFrame(name: name, open: EmailHTMLTag.build(name, attributes))
    }

    func renamed(_ newName: String) -> EmailMarkupFrame {
        EmailMarkupFrame(name: newName, open: EmailHTMLTag.renamed(open, to: newName), id: id)
    }

    func cloned() -> EmailMarkupFrame { EmailMarkupFrame(name: name, open: open) }

    var close: String { "</\(name)>" }
    var href: String? { name == "a" ? EmailHTMLTag.attribute("href", in: open) : nil }
}

/// The elements around a character, outermost first. An object so runs merge by value.
final class EmailMarkupStack: NSObject, Sendable {
    let frames: [EmailMarkupFrame]

    init(_ frames: [EmailMarkupFrame]) { self.frames = frames }

    override func isEqual(_ object: Any?) -> Bool { (object as? EmailMarkupStack)?.frames == frames }
    override var hash: Int { frames.hashValue }

    static let empty = EmailMarkupStack([])
}

/// Markup with no editable words, kept verbatim at its place in the text.
final class EmailMarkupAtom: NSObject, Sendable {
    enum Kind: Sendable { case image, comment, style, script, rule, document, embedded, aiBlock, other }

    let raw: String
    let kind: Kind
    let label: String

    init(raw: String, kind: Kind, label: String) {
        self.raw = raw
        self.kind = kind
        self.label = label
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? EmailMarkupAtom else { return false }
        return other === self
    }
    override var hash: Int { ObjectIdentifier(self).hashValue }

    var imageSource: String? { kind == .image ? EmailHTMLTag.attribute("src", in: raw) : nil }

    /// The `data-ai-var` id of a per-recipient AI block.
    var aiBlockID: String? { kind == .aiBlock ? EmailHTMLTag.attribute("data-ai-var", in: raw) : nil }

    /// An AI block element as one chip, named from its config when that reads.
    static func aiBlock(_ raw: String) -> EmailMarkupAtom {
        EmailMarkupAtom(raw: raw, kind: .aiBlock, label: aiBlockLabel(raw))
    }

    static func aiBlockLabel(_ raw: String) -> String {
        guard let config = EmailHTMLTag.attribute("data-ai-config", in: raw),
              let data = Data(base64Encoded: config.trimmingCharacters(in: .whitespacesAndNewlines)),
              let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "AI block" }
        let name = (doc["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "AI block" : "AI: " + name
    }

    /// Whether an opening tag starts an AI block element.
    static func opensAIBlock(_ tag: String) -> Bool {
        EmailHTMLTag.tagName(tag).lowercased() == "span" && EmailHTMLTag.attribute("data-ai-var", in: tag) != nil
    }
}

extension NSAttributedString.Key {
    static let emailBlocks = NSAttributedString.Key("warmbly.email.blocks")
    static let emailInline = NSAttributedString.Key("warmbly.email.inline")
    static let emailAtom = NSAttributedString.Key("warmbly.email.atom")
}

// MARK: - Element classes

enum EmailHTMLElements {
    static let void: Set<String> = [
        "br", "img", "hr", "wbr", "meta", "link", "input", "col", "area", "base", "embed", "param", "source", "track", "keygen",
    ]
    /// Elements whose whole source, children included, is kept as one atom.
    static let opaque: Set<String> = [
        "script", "style", "title", "textarea", "noscript", "xmp", "template", "head", "svg", "math", "object",
        "iframe", "select", "video", "audio", "map", "picture", "canvas", "frameset", "noframes",
    ]
    static let block: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "dd", "details", "dialog", "dir", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup",
        "li", "main", "menu", "nav", "ol", "p", "pre", "section", "summary", "table", "tbody", "thead", "tfoot", "tr",
        "td", "th", "caption", "colgroup", "ul", "html", "body", "legend",
    ]
    /// Blocks that hold one paragraph: a new line inside one starts a sibling, not a <br>.
    static let paragraph: Set<String> = [
        "p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "pre", "dt", "dd", "center", "address", "figcaption", "summary",
    ]
    static let headings: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
    static let bold: Set<String> = ["b", "strong"]
    static let italic: Set<String> = ["i", "em", "cite", "var", "dfn"]
    static let underline: Set<String> = ["u", "ins"]
    static let strike: Set<String> = ["s", "strike", "del"]
    static let mono: Set<String> = ["code", "kbd", "samp", "tt"]
}

// MARK: - Tags and attributes

enum EmailHTMLTag {
    /// Attributes of an opening tag in source order; a bare attribute has a nil value.
    static func attributes(_ tag: String) -> [(name: String, value: String?)] {
        var out: [(String, String?)] = []
        let s = Array(tag.unicodeScalars)
        var i = 0
        guard i < s.count, s[i] == "<" else { return out }
        i += 1
        while i < s.count, !isSpace(s[i]), s[i] != ">", s[i] != "/" { i += 1 }
        while i < s.count {
            while i < s.count, isSpace(s[i]) || s[i] == "/" { i += 1 }
            guard i < s.count, s[i] != ">" else { break }
            var name = ""
            while i < s.count, !isSpace(s[i]), s[i] != "=", s[i] != ">", !(s[i] == "/" && i + 1 < s.count && s[i + 1] == ">") {
                name.unicodeScalars.append(s[i]); i += 1
            }
            while i < s.count, isSpace(s[i]) { i += 1 }
            var value: String?
            if i < s.count, s[i] == "=" {
                i += 1
                while i < s.count, isSpace(s[i]) { i += 1 }
                var v = ""
                if i < s.count, s[i] == "\"" || s[i] == "'" {
                    let quote = s[i]; i += 1
                    while i < s.count, s[i] != quote { v.unicodeScalars.append(s[i]); i += 1 }
                    i += 1
                } else {
                    while i < s.count, !isSpace(s[i]), s[i] != ">" { v.unicodeScalars.append(s[i]); i += 1 }
                }
                value = EmailHTMLText.decode(v)
            }
            if !name.isEmpty { out.append((name.lowercased(), value)) }
        }
        return out
    }

    static func attribute(_ name: String, in tag: String) -> String? {
        attributes(tag).first { $0.name == name }.flatMap { $0.value }
    }

    static func build(_ name: String, _ attributes: [(String, String)]) -> String {
        var tag = "<" + name
        for (key, value) in attributes { tag += " \(key)=\"\(escapeAttribute(value))\"" }
        return tag + ">"
    }

    /// The tag with one attribute set (nil removes it); everything else written back as parsed.
    static func setting(_ attribute: String, to value: String?, in tag: String) -> String {
        let name = tagName(tag)
        var attrs = attributes(tag)
        if let index = attrs.firstIndex(where: { $0.name == attribute }) {
            if let value { attrs[index].value = value } else { attrs.remove(at: index) }
        } else if let value {
            attrs.append((attribute, value))
        }
        let selfClosing = tag.hasSuffix("/>")
        var out = "<" + name
        for attr in attrs {
            out += " " + attr.name
            if let v = attr.value { out += "=\"\(escapeAttribute(v))\"" }
        }
        return out + (selfClosing ? " />" : ">")
    }

    /// A CSS declaration list with one property set or removed.
    static func settingStyle(_ property: String, to value: String?, in style: String) -> String {
        var decls = style.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        decls.removeAll { $0.split(separator: ":", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased() == property }
        if let value { decls.append("\(property):\(value)") }
        return decls.joined(separator: ";")
    }

    static func styleValue(_ property: String, in style: String) -> String? {
        for decl in style.split(separator: ";") {
            let parts = decl.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == property else { continue }
            return parts[1].trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    static func renamed(_ tag: String, to name: String) -> String {
        guard tag.hasPrefix("<") else { return "<\(name)>" }
        let old = tagName(tag)
        return "<" + name + tag.dropFirst(1 + old.count)
    }

    static func tagName(_ tag: String) -> String {
        var name = ""
        for scalar in tag.unicodeScalars.dropFirst() {
            if isSpace(scalar) || scalar == ">" || scalar == "/" { break }
            name.unicodeScalars.append(scalar)
        }
        return name
    }

    static func escapeAttribute(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    static func isSpace(_ s: Unicode.Scalar) -> Bool { s == " " || s == "\t" || s == "\n" || s == "\r" || s == "\u{0C}" }
}

// MARK: - Text and entities

enum EmailHTMLText {
    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}", "copy": "©", "reg": "®",
        "trade": "™", "hellip": "…", "mdash": "—", "ndash": "–", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
        "bull": "•", "middot": "·", "euro": "€", "pound": "£", "yen": "¥", "cent": "¢", "sect": "§", "deg": "°",
        "times": "×", "divide": "÷", "laquo": "«", "raquo": "»", "zwnj": "\u{200C}", "zwj": "\u{200D}", "shy": "\u{00AD}",
        "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}", "rarr": "→", "larr": "←", "para": "¶", "dagger": "†",
        "iexcl": "¡", "iquest": "¿", "plusmn": "±", "frac12": "½", "frac14": "¼", "frac34": "¾", "micro": "µ",
    ]

    /// Decodes character references; `unknown` collects any it cannot read, which are left as written.
    static func decode(_ text: String, unknown: UnsafeMutablePointer<Bool>? = nil) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[rest.startIndex ..< amp]
            let after = rest.index(after: amp)
            let semi = rest[after...].prefix(12).firstIndex(of: ";")
            if let semi {
                let body = rest[after ..< semi]
                if let decoded = reference(String(body)) {
                    out += decoded
                    rest = rest[rest.index(after: semi)...]
                    continue
                }
                if !body.isEmpty, body.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "#" }) { unknown?.pointee = true }
            }
            out.append("&")
            rest = rest[after...]
        }
        return out + rest
    }

    private static func reference(_ body: String) -> String? {
        if body.hasPrefix("#x") || body.hasPrefix("#X") {
            return UInt32(body.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
        }
        if body.hasPrefix("#") { return UInt32(body.dropFirst()).flatMap(Unicode.Scalar.init).map { String($0) } }
        return named[body]
    }

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\u{00A0}": out += "&nbsp;"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

// MARK: - Tokenizer

struct EmailHTMLToken {
    enum Kind { case text, open, close, comment, declaration }
    var kind: Kind
    var name = ""
    var raw: String
    var selfClosing = false
}

enum EmailHTMLTokenizer {
    static func tokens(_ html: String) -> [EmailHTMLToken] {
        let s = Array(html.unicodeScalars)
        var out: [EmailHTMLToken] = []
        var text = String.UnicodeScalarView()
        var i = 0

        func flush() {
            guard !text.isEmpty else { return }
            out.append(EmailHTMLToken(kind: .text, raw: String(text)))
            text = String.UnicodeScalarView()
        }
        func slice(_ from: Int, _ to: Int) -> String {
            var v = String.UnicodeScalarView()
            v.append(contentsOf: s[from ..< min(to, s.count)])
            return String(v)
        }
        func find(_ needle: String, from: Int, caseInsensitive: Bool = false) -> Int? {
            let n = Array(needle.unicodeScalars)
            guard !n.isEmpty, from <= s.count - n.count else { return nil }
            var j = from
            while j <= s.count - n.count {
                var k = 0
                while k < n.count {
                    let a = s[j + k], b = n[k]
                    let same = caseInsensitive ? String(a).lowercased() == String(b).lowercased() : a == b
                    if !same { break }
                    k += 1
                }
                if k == n.count { return j }
                j += 1
            }
            return nil
        }
        func isLetter(_ c: Unicode.Scalar) -> Bool { CharacterSet.letters.contains(c) && c.isASCII }

        while i < s.count {
            guard s[i] == "<", i + 1 < s.count else { text.append(s[i]); i += 1; continue }
            let c = s[i + 1]
            if c == "!", find("<!--", from: i) == i {
                flush()
                let end = find("-->", from: i + 4).map { $0 + 3 } ?? s.count
                out.append(EmailHTMLToken(kind: .comment, raw: slice(i, end)))
                i = end
            } else if c == "!" || c == "?" {
                flush()
                let end = find(">", from: i).map { $0 + 1 } ?? s.count
                out.append(EmailHTMLToken(kind: .declaration, raw: slice(i, end)))
                i = end
            } else if c == "/", i + 2 < s.count, isLetter(s[i + 2]) {
                flush()
                let end = find(">", from: i).map { $0 + 1 } ?? s.count
                let raw = slice(i, end)
                out.append(EmailHTMLToken(kind: .close, name: EmailHTMLTag.tagName("<" + raw.dropFirst(2)).lowercased(), raw: raw))
                i = end
            } else if isLetter(c) {
                // The tag ends at the first '>' outside a quoted value.
                var j = i + 1
                var quote: Unicode.Scalar?
                while j < s.count {
                    let ch = s[j]
                    if let q = quote { if ch == q { quote = nil } } else if ch == "\"" || ch == "'" {
                        // Only a quote that opens a value counts; an apostrophe in a bare word does not.
                        if j > 0, s[j - 1] == "=" || EmailHTMLTag.isSpace(s[j - 1]) { quote = ch }
                    } else if ch == ">" { break }
                    j += 1
                }
                guard j < s.count else { text.append(s[i]); i += 1; continue }
                flush()
                let raw = slice(i, j + 1)
                let name = EmailHTMLTag.tagName(raw).lowercased()
                var token = EmailHTMLToken(kind: .open, name: name, raw: raw, selfClosing: raw.hasSuffix("/>"))
                i = j + 1
                if EmailHTMLElements.opaque.contains(name), !token.selfClosing {
                    // The element's whole source, children and all, becomes one token.
                    let close = find("</" + name, from: i, caseInsensitive: true)
                    let end = close.flatMap { find(">", from: $0) }.map { $0 + 1 } ?? s.count
                    token.raw = raw + slice(i, end)
                    token.selfClosing = true
                    if close == nil { token.name = "!unclosed:" + name }
                    i = end
                }
                out.append(token)
            } else {
                text.append(s[i]); i += 1
            }
        }
        flush()
        return out
    }
}

// MARK: - Reading HTML into editable text

struct EmailHTMLReadResult {
    var text: NSAttributedString
    /// What a visual edit would change beyond the words, for an explicit opt-in. Empty when lossless.
    var losses: [String]
    /// Kinds of markup kept but shown as chips, for the editor's notice.
    var atoms: Set<EmailMarkupAtom.Kind>
    var hasLayout: Bool
}

enum EmailHTMLReader {
    static func read(_ html: String) -> EmailHTMLReadResult {
        var state = ReaderState()
        for token in EmailHTMLTokenizer.tokens(html) { state.consume(token) }
        state.finish()
        return EmailHTMLReadResult(text: state.out, losses: state.losses.sorted(), atoms: state.atomKinds, hasLayout: state.hasLayout)
    }

    /// Plain text typed into a fresh editor, one paragraph per line.
    static func fromPlain(_ plain: String, leaf: String) -> NSAttributedString {
        let out = NSMutableAttributedString(string: "")
        let lines = plain.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            let stack = EmailMarkupStack([.make(leaf)])
            let attrs: [NSAttributedString.Key: Any] = [.emailBlocks: stack, .emailInline: EmailMarkupStack.empty]
            out.append(NSAttributedString(string: line + (index < lines.count - 1 ? "\n" : ""), attributes: attrs))
        }
        return out
    }
}

private struct ReaderState {
    let out = NSMutableAttributedString(string: "")
    var blocks: [EmailMarkupFrame] = []
    var inline: [EmailMarkupFrame] = []
    var losses = Set<String>()
    var atomKinds = Set<EmailMarkupAtom.Kind>()
    var hasLayout = false
    /// Where the current paragraph starts in `out`.
    var paragraphStart = 0
    /// Paragraphs emitted, so a block closing with none of its own still gets its empty line.
    var paragraphs = 0
    var openedAt: [Int: Int] = [:]
    /// An AI block element being read whole: its source so far and how many spans are open in it.
    var block: (raw: String, depth: Int)?

    private var inPre: Bool { blocks.contains { $0.name == "pre" } }
    private var paragraphEmpty: Bool { out.length == paragraphStart }

    private var attributes: [NSAttributedString.Key: Any] {
        [.emailBlocks: EmailMarkupStack(blocks), .emailInline: EmailMarkupStack(inline)]
    }

    mutating func consume(_ token: EmailHTMLToken) {
        if var reading = block {
            reading.raw += token.raw
            if token.kind == .open, token.name == "span", !token.selfClosing { reading.depth += 1 }
            if token.kind == .close, token.name == "span" { reading.depth -= 1 }
            if reading.depth > 0 {
                block = reading
            } else {
                block = nil
                appendAtom(.aiBlock(reading.raw))
            }
            return
        }
        // An AI block is one opaque element, so editing the words around it can never cut its token.
        if token.kind == .open, token.name == "span", EmailMarkupAtom.opensAIBlock(token.raw) {
            if token.selfClosing { appendAtom(.aiBlock(token.raw)) } else { block = (token.raw, 1) }
            return
        }
        switch token.kind {
        case .text: appendText(token.raw)
        case .comment:
            let conditional = token.raw.hasPrefix("<!--[if")
            appendAtom(EmailMarkupAtom(raw: token.raw, kind: .comment, label: conditional ? "Outlook-only markup" : "Comment"))
        case .declaration:
            appendAtom(EmailMarkupAtom(raw: token.raw, kind: .document, label: "Document type"))
        case .open: open(token)
        case .close: close(token.name)
        }
    }

    private mutating func open(_ token: EmailHTMLToken) {
        let name = token.name
        if name.hasPrefix("!unclosed:") {
            losses.insert("An unclosed <\(name.dropFirst(10))> element runs to the end and would be closed")
            appendAtom(atom(for: String(name.dropFirst(10)), raw: token.raw))
            return
        }
        if name == "br" {
            appendBreak()
            return
        }
        if EmailHTMLElements.void.contains(name) || EmailHTMLElements.opaque.contains(name) {
            appendAtom(atom(for: name, raw: token.raw))
            return
        }
        if token.selfClosing {
            appendAtom(EmailMarkupAtom(raw: token.raw, kind: .other, label: "<\(name)>"))
            return
        }
        let frame = EmailMarkupFrame(name: name, open: token.raw)
        if EmailHTMLElements.block.contains(name) {
            if ["table", "td", "th", "tr"].contains(name) { hasLayout = true }
            endParagraph()
            // A block inside an inline element makes that element a container.
            if !inline.isEmpty {
                blocks += inline
                inline = []
            }
            implicitlyClose(before: name)
            blocks.append(frame)
            openedAt[frame.id] = paragraphs
        } else {
            inline.append(frame)
        }
    }

    private mutating func implicitlyClose(before name: String) {
        guard let top = blocks.last else { return }
        let closesP: Set<String> = EmailHTMLElements.block.subtracting(["li", "td", "th", "tr", "tbody", "thead", "tfoot", "dd", "dt", "caption"])
        if top.name == "p", closesP.contains(name) || name == "li" { popBlock() }
        if name == "li", let li = blocks.lastIndex(where: { $0.name == "li" }),
           !blocks[li...].contains(where: { $0.name == "ul" || $0.name == "ol" }) {
            closeBlocks(from: li)
        }
        if name == "td" || name == "th", let cell = blocks.lastIndex(where: { $0.name == "td" || $0.name == "th" }),
           !blocks[cell...].contains(where: { $0.name == "table" }) {
            closeBlocks(from: cell)
        }
        if name == "tr", let row = blocks.lastIndex(where: { $0.name == "tr" }),
           !blocks[row...].contains(where: { $0.name == "table" }) {
            closeBlocks(from: row)
        }
        if (name == "dd" || name == "dt"), let item = blocks.lastIndex(where: { $0.name == "dd" || $0.name == "dt" }) {
            closeBlocks(from: item)
        }
    }

    private mutating func popBlock() { closeBlocks(from: blocks.count - 1) }

    private mutating func closeBlocks(from index: Int) {
        guard index >= 0, index < blocks.count else { return }
        endParagraph(closing: blocks[index...].last)
        blocks.removeSubrange(index...)
    }

    private mutating func close(_ name: String) {
        if name == "br" { appendBreak(); return }
        if let index = inline.lastIndex(where: { $0.name == name }) {
            if index != inline.count - 1 { losses.insert("Overlapping tags would be nested again") }
            inline.removeSubrange(index...)
            return
        }
        guard let index = blocks.lastIndex(where: { $0.name == name }) else {
            losses.insert("A stray </\(name)> with no opening tag would be dropped")
            return
        }
        if !inline.isEmpty {
            losses.insert("Inline tags left open at a block's end would be closed there")
            inline = []
        }
        let implicit: Set<String> = ["p", "li", "td", "th", "tr", "tbody", "thead", "tfoot", "dd", "dt", "option", "html", "body"]
        if blocks[(index + 1)...].contains(where: { !implicit.contains($0.name) }) {
            losses.insert("Tags left open inside </\(name)> would be closed")
        }
        closeBlocks(from: index)
    }

    private func atom(for name: String, raw: String) -> EmailMarkupAtom {
        switch name {
        case "img":
            let alt = EmailHTMLTag.attribute("alt", in: raw)?.trimmingCharacters(in: .whitespaces) ?? ""
            return EmailMarkupAtom(raw: raw, kind: .image, label: alt.isEmpty ? "Image" : alt)
        case "hr": return EmailMarkupAtom(raw: raw, kind: .rule, label: "Divider")
        case "style": return EmailMarkupAtom(raw: raw, kind: .style, label: "Style block")
        case "script", "noscript": return EmailMarkupAtom(raw: raw, kind: .script, label: "Script (never runs)")
        case "head": return EmailMarkupAtom(raw: raw, kind: .document, label: "Document head")
        case "meta", "link", "base", "title": return EmailMarkupAtom(raw: raw, kind: .document, label: "<\(name)>")
        default: return EmailMarkupAtom(raw: raw, kind: .embedded, label: "<\(name)>")
        }
    }

    private mutating func appendAtom(_ atom: EmailMarkupAtom) {
        atomKinds.insert(atom.kind)
        var attrs = attributes
        attrs[.emailAtom] = atom
        out.append(NSAttributedString(string: "\u{FFFC}", attributes: attrs))
    }

    private mutating func appendBreak() {
        out.append(NSAttributedString(string: "\u{2028}", attributes: attributes))
    }

    private mutating func appendText(_ raw: String) {
        var unknown = false
        var text = EmailHTMLText.decode(raw, unknown: &unknown)
        if unknown { losses.insert("A character reference the editor cannot read would be escaped") }
        if inPre {
            if paragraphEmpty, text.hasPrefix("\n") { text.removeFirst() }
            text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\u{2028}")
        } else {
            var collapsed = ""
            var space = false
            for scalar in text.unicodeScalars {
                if EmailHTMLTag.isSpace(scalar) { space = true; continue }
                if space { collapsed += " " }
                space = false
                collapsed.unicodeScalars.append(scalar)
            }
            if space { collapsed += " " }
            text = collapsed
            let last: unichar? = paragraphEmpty ? nil : (out.string as NSString).character(at: out.length - 1)
            if text.hasPrefix(" "), last == nil || last == 0x20 || last == 0x2028 { text.removeFirst() }
        }
        guard !text.isEmpty else { return }
        out.append(NSAttributedString(string: text, attributes: attributes))
    }

    /// Ends the paragraph being written. `closing` is the block that ends it, so an empty one keeps its line.
    private mutating func endParagraph(closing: EmailMarkupFrame? = nil) {
        trimParagraphEnd()
        if paragraphEmpty {
            // A block that held nothing of its own is still a line in the message.
            guard let closing, openedAt[closing.id] == paragraphs, closing.id == blocks.last?.id else { return }
        }
        var attrs = attributes
        attrs[.emailInline] = EmailMarkupStack.empty
        out.append(NSAttributedString(string: "\n", attributes: attrs))
        paragraphStart = out.length
        paragraphs += 1
    }

    /// Trailing spaces and one trailing <br> render as nothing at a line box's end.
    private mutating func trimParagraphEnd() {
        let string = out.string as NSString
        var end = out.length
        if !inPre { while end > paragraphStart, string.character(at: end - 1) == 0x20 { end -= 1 } }
        if end > paragraphStart, string.character(at: end - 1) == 0x2028 { end -= 1 }
        if end < out.length { out.deleteCharacters(in: NSRange(location: end, length: out.length - end)) }
    }

    mutating func finish() {
        if let reading = block {
            block = nil
            losses.insert("An unclosed AI block runs to the end and would be closed")
            appendAtom(.aiBlock(reading.raw))
        }
        if !inline.isEmpty, inline.contains(where: { !["font", "span", "a", "b", "i", "u", "strong", "em"].contains($0.name) }) {
            losses.insert("Inline tags left open at the end would be closed")
        }
        inline = []
        while !blocks.isEmpty { popBlock() }
        trimParagraphEnd()
        // The last paragraph's newline is implied, unless it is an empty line of its own.
        let string = out.string as NSString
        if out.length >= 2, string.character(at: out.length - 1) == 0x0A, string.character(at: out.length - 2) != 0x0A {
            out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1))
        }
    }
}

// MARK: - Writing editable text back to HTML

enum EmailHTMLWriter {
    static func html(from text: NSAttributedString) -> String {
        let string = text.string as NSString
        var paragraphs: [(content: NSRange, stack: [EmailMarkupFrame])] = []
        var start = 0
        for index in 0 ... string.length {
            let atEnd = index == string.length
            if !atEnd, string.character(at: index) != 0x0A, string.character(at: index) != 0x2029 { continue }
            let content = NSRange(location: start, length: index - start)
            if atEnd, content.length == 0 { break }
            let probe = content.length > 0 ? content.location : index
            let stack = probe < string.length ? (text.attribute(.emailBlocks, at: probe, effectiveRange: nil) as? EmailMarkupStack)?.frames ?? [] : []
            paragraphs.append((content, stack))
            start = index + 1
        }

        var html = ""
        var open: [EmailMarkupFrame] = []
        for (index, paragraph) in paragraphs.enumerated() {
            let stack = paragraph.stack
            var shared = 0
            while shared < min(open.count, stack.count), open[shared].id == stack[shared].id { shared += 1 }
            if index > 0, shared == open.count, shared == stack.count {
                // Same element as the line before: a paragraph block repeats, anything else breaks the line.
                if let leaf = stack.last, EmailHTMLElements.paragraph.contains(leaf.name) {
                    shared -= 1
                } else {
                    html += "<br>"
                }
            }
            for frame in open[shared...].reversed() { html += frame.close }
            for frame in stack[shared...] { html += frame.open }
            open = stack

            let content = paragraph.content
            let pre = stack.contains { $0.name == "pre" }
            let body = inline(text, content, pre: pre)
            html += body
            let joinsNext = index + 1 < paragraphs.count && sameElement(stack, paragraphs[index + 1].stack)
            let endsInBreak = content.length > 0 && string.character(at: NSMaxRange(content) - 1) == 0x2028
            if !pre {
                // A line box ending at a block edge drops one trailing <br>, so an empty or break-ended line needs one more.
                let leafIsParagraph = stack.last.map { EmailHTMLElements.paragraph.contains($0.name) } ?? false
                if content.length == 0 {
                    if leafIsParagraph || (stack.isEmpty && !joinsNext) { html += "<br>" }
                } else if endsInBreak, !joinsNext {
                    html += "<br>"
                }
            }
        }
        for frame in open.reversed() { html += frame.close }
        return html
    }

    private static func sameElement(_ a: [EmailMarkupFrame], _ b: [EmailMarkupFrame]) -> Bool {
        guard a.map(\.id) == b.map(\.id) else { return false }
        return !(a.last.map { EmailHTMLElements.paragraph.contains($0.name) } ?? false)
    }

    private static func inline(_ text: NSAttributedString, _ range: NSRange, pre: Bool) -> String {
        guard range.length > 0 else { return "" }
        var html = ""
        var open: [EmailMarkupFrame] = []
        text.enumerateAttributes(in: range) { attrs, runRange, _ in
            let stack = (attrs[.emailInline] as? EmailMarkupStack)?.frames ?? []
            var shared = 0
            while shared < min(open.count, stack.count), open[shared].id == stack[shared].id { shared += 1 }
            for frame in open[shared...].reversed() { html += frame.close }
            for frame in stack[shared...] { html += frame.open }
            open = stack
            if let atom = attrs[.emailAtom] as? EmailMarkupAtom {
                html += atom.raw
                // One attachment character per atom; a run of several repeats the same source.
                let extra = runRange.length - 1
                if extra > 0 { html += String(repeating: atom.raw, count: extra) }
                return
            }
            let chunk = (text.string as NSString).substring(with: runRange)
                .replacingOccurrences(of: "\u{FFFC}", with: "")
            let escaped = EmailHTMLText.escape(chunk)
            html += escaped.replacingOccurrences(of: "\u{2028}", with: pre ? "\n" : "<br>")
        }
        for frame in open.reversed() { html += frame.close }
        return html
    }
}

// MARK: - Plain-text alternative

enum EmailPlainText {
    /// The plain alternative the web editor generates from HTML (`signatureToPlain`).
    static func from(html: String) -> String {
        // Opaque elements (style, script, title, head) arrive as one token, so their text never lands here.
        var text = ""
        for token in EmailHTMLTokenizer.tokens(html) {
            switch token.kind {
            case .text:
                text += EmailHTMLText.decode(token.raw)
            case .open:
                if token.name == "br" { text += "\n" }
            case .close:
                if ["p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "tr"].contains(token.name) { text += "\n" }
            case .comment, .declaration:
                break
            }
        }
        var collapsed = ""
        var spaces = false
        for scalar in text.unicodeScalars {
            if scalar == " " || scalar == "\t" { spaces = true; continue }
            if spaces { collapsed += " " }
            spaces = false
            collapsed.unicodeScalars.append(scalar)
        }
        if spaces { collapsed += " " }
        while collapsed.contains("\n\n\n") { collapsed = collapsed.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The plain alternative as the web's `htmlToPlain` makes it: alt text as `[alt]`, hidden elements dropped, links followed by their address.
    static func outreach(html: String) -> String {
        var text = ""
        /// Open elements whose content is skipped (hidden or display:none), by name.
        var hidden: [String] = []
        /// Open links: their address and where their words start in `text`.
        var links: [(href: String?, start: String.Index)] = []
        for token in EmailHTMLTokenizer.tokens(html) {
            switch token.kind {
            case .text:
                if hidden.isEmpty { text += EmailHTMLText.decode(token.raw) }
            case .open:
                if !hidden.isEmpty {
                    if token.name == hidden.last, !token.selfClosing, !EmailHTMLElements.void.contains(token.name) { hidden.append(token.name) }
                    continue
                }
                if isHidden(token.raw), !token.selfClosing, !EmailHTMLElements.void.contains(token.name),
                   !EmailHTMLElements.opaque.contains(token.name) {
                    hidden.append(token.name)
                    continue
                }
                switch token.name {
                case "br":
                    text += "\n"
                case "img":
                    let alt = EmailHTMLText.decode(EmailHTMLTag.attribute("alt", in: token.raw) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !alt.isEmpty { text += "[\(alt)]" }
                case "a" where !token.selfClosing:
                    let href = EmailHTMLTag.attribute("href", in: token.raw).map { EmailHTMLText.decode($0) }?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    links.append((href, text.endIndex))
                default:
                    break
                }
            case .close:
                if !hidden.isEmpty {
                    if token.name == hidden.last { hidden.removeLast() }
                    continue
                }
                if token.name == "a", let link = links.popLast() {
                    if let href = link.href, let scheme = href.split(separator: ":", maxSplits: 1).first?.lowercased(),
                       ["http", "https", "mailto"].contains(scheme), link.start <= text.endIndex {
                        let label = text[link.start...].split(whereSeparator: \.isWhitespace).joined(separator: " ")
                        if label.isEmpty { text += href } else if label != href, "mailto:" + label != href { text += " (\(href))" }
                    }
                }
                if ["p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "tr"].contains(token.name) { text += "\n" }
            case .comment, .declaration:
                break
            }
        }
        return tidy(text)
    }

    /// `hidden`, or an inline style with display:none, which the web drops from the text.
    private static func isHidden(_ tag: String) -> Bool {
        let attributes = EmailHTMLTag.attributes(tag)
        if attributes.contains(where: { $0.name.lowercased() == "hidden" }) { return true }
        guard let style = attributes.first(where: { $0.name.lowercased() == "style" })?.value else { return false }
        return style.range(of: #"display\s*:\s*none"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Runs of spaces and tabs to one space, at most one blank line, trimmed.
    private static func tidy(_ text: String) -> String {
        var collapsed = ""
        var spaces = false
        for scalar in text.unicodeScalars {
            if scalar == " " || scalar == "\t" { spaces = true; continue }
            if spaces { collapsed += " " }
            spaces = false
            collapsed.unicodeScalars.append(scalar)
        }
        if spaces { collapsed += " " }
        while collapsed.contains("\n\n\n") { collapsed = collapsed.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Plain text written as HTML lines, for starting the HTML version from it.
    static func html(from plain: String, leaf: String) -> String {
        plain.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            .map { line in "<\(leaf)>" + (line.isEmpty ? "<br>" : EmailHTMLText.escape(line)) + "</\(leaf)>" }
            .joined()
    }
}

// MARK: - Links

enum EmailLink {
    /// The href to write for what someone typed, or nil when it cannot be a link in an email.
    static func href(_ raw: String) -> String? {
        let href = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !href.isEmpty else { return nil }
        if href.contains("{{") { return href }
        let bare = String(href.unicodeScalars.filter { $0.value > 0x20 }).lowercased()
        if let colon = bare.firstIndex(of: ":"), bare[..<colon].allSatisfy({ $0.isLetter || $0.isNumber || "+.-".contains($0) }) {
            let scheme = String(bare[..<colon])
            return allowedSchemes.contains(scheme) ? href : nil
        }
        if href.hasPrefix("//") { return "https:" + href }
        if href.range(of: #"^[^\s/@]+\.[^\s/]"#, options: .regularExpression) != nil { return "https://" + href }
        if href.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil { return "mailto:" + href }
        return nil
    }

    static let allowedSchemes: Set<String> = ["http", "https", "mailto", "tel", "sms"]

    static func frame(_ href: String) -> EmailMarkupFrame {
        .make("a", attributes: [("href", href), ("target", "_blank"), ("rel", "noopener noreferrer nofollow")])
    }
}

// MARK: - Library images

enum EmailImageMarkup {
    /// The tag the web editor writes for a library image placed at the caret.
    static func tag(url: String, alt: String, width: Int? = nil) -> String {
        var style = ["display:block", "max-width:100%", "height:auto", "border:0"]
        if let width { style.append("width:\(width)px") }
        style.append("margin:0 auto 0 0")
        var attrs: [(String, String)] = [("src", url), ("alt", alt)]
        if let width { attrs.append(("width", String(width))) }
        attrs.append(("data-align", "left"))
        attrs.append(("style", style.joined(separator: ";")))
        return EmailHTMLTag.build("img", attrs)
    }

    /// The image tag at a new width, nil for its own size; everything else as written.
    static func resized(_ tag: String, width: Int?) -> String {
        var out = EmailHTMLTag.setting("width", to: width.map(String.init), in: tag)
        let style = EmailHTMLTag.attribute("style", in: out) ?? ""
        let next = EmailHTMLTag.settingStyle("width", to: width.map { "\($0)px" }, in: style)
        out = EmailHTMLTag.setting("style", to: next.isEmpty ? nil : next, in: out)
        return out
    }

    static func width(of tag: String) -> Int? {
        if let raw = EmailHTMLTag.attribute("width", in: tag), let value = Int(raw) { return value }
        if let style = EmailHTMLTag.attribute("style", in: tag), let value = EmailHTMLTag.styleValue("width", in: style),
           value.hasSuffix("px") { return Int(value.dropLast(2)) }
        return nil
    }

    static let bodyWidth = 600
}

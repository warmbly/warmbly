import Foundation

// Passage <-> AI text round-trip (web richTextPassage.ts); a selection holding wordless markup is refused, not flattened.

/// Opts an editor into AI writing; live permissions are still checked before every run and insert.
struct EmailEditorAI: Sendable {
    /// Ask for merge fields in Go-template form, as a campaign template uses them.
    var mergeFields: Bool

    init(mergeFields: Bool = false) {
        self.mergeFields = mergeFields
    }
}

/// Text view, revision and range an edit was chosen in; it lands only while all three still hold.
struct EmailEditorAnchor: Equatable {
    let view: ObjectIdentifier
    let revision: Int
    let range: NSRange
}

/// What the AI writer is asked for.
enum EmailAIIntent: Sendable {
    /// Words written at the caret through /generation/write.
    case write
    /// The selection rewritten through /generation/edit.
    case rewrite
}

/// A passage frozen when the member asked, with everything needed to put an answer back.
struct EmailAIPassage: Identifiable {
    let id = UUID()
    let intent: EmailAIIntent
    let anchor: EmailEditorAnchor
    /// The selection as sent (rewrite), empty for a caret.
    let text: String
    /// The draft before the caret (write) or the whole draft around the passage (rewrite), as text.
    let context: String
    /// AI blocks inside the passage by id, restored as the same element when the answer keeps their token.
    let blocks: [String: EmailMarkupAtom]
    /// Links inside the passage by href, so a kept link keeps its other attributes.
    let links: [String: EmailMarkupFrame]
    /// Inline markup around all of the passage (a font span, say); the answer keeps it.
    let inline: [EmailMarkupFrame]
    /// The block markup of each paragraph the passage touches, reused in order for the answer's paragraphs.
    let paragraphs: [[EmailMarkupFrame]]
    /// Bold, italic or other styling covered only part of the selection and will not carry over.
    let partialStyling: Bool
    /// The selection was widened so it no longer cuts through a field or an AI block.
    let widened: Bool
    /// The character before the caret, for spacing a written insertion.
    let precedingCharacter: unichar?
    /// The paragraph element this editor writes, for a new paragraph after a heading.
    let defaultLeaf: String
}

struct EmailAIRefusal: Error, Sendable {
    let message: String
}

/// An answer read back into editor text, with what the member should know before inserting it.
struct EmailAIProposal {
    let raw: String
    let text: NSAttributedString
    /// The answer as text, for comparing and for a refinement.
    let plain: String
    let notes: [String]
    /// Why it cannot be inserted, when it cannot.
    let refusal: String?
    let unchanged: Bool
}

enum EmailAIPassages {
    /// `editMaxTextLen` and `editMaxInstructionLen` on the server, in characters (runes).
    static let textLimit = 8000
    static let instructionLimit = 2000
    /// `writeMaxPromptLen`, in bytes.
    static let promptLimit = 8000
    /// The web trims tone context below the server's cap so a long body never fails a rewrite.
    static let contextLimit = 6000
    static let writeContextWindow = 1500

    static let continueInstruction = "Continue the draft naturally from the cursor, adding the next sentence or two."

    // MARK: Capture

    static func capture(_ text: NSAttributedString, selection: NSRange, anchorView: ObjectIdentifier, revision: Int,
                        fallbackTyping: [NSAttributedString.Key: Any], defaultLeaf: String) -> Result<EmailAIPassage, EmailAIRefusal> {
        let string = text.string as NSString
        let length = string.length
        guard selection.length > 0, selection.location < length else {
            return .success(caret(text, at: min(max(0, selection.location), length), view: anchorView, revision: revision,
                                  fallbackTyping: fallbackTyping, defaultLeaf: defaultLeaf))
        }
        var range = NSRange(location: selection.location, length: min(selection.length, length - selection.location))
        range = string.rangeOfComposedCharacterSequences(for: range)
        // A selection running into the next paragraph would hand back a blank paragraph nobody typed.
        while range.length > 0, EmailRichEditing.isTerminator(string.character(at: NSMaxRange(range) - 1)) { range.length -= 1 }
        while range.length > 0, EmailRichEditing.isTerminator(string.character(at: range.location)) {
            range.location += 1
            range.length -= 1
        }
        var widened = false
        for token in tokenRanges(in: string as String) where NSIntersectionRange(token, range).length > 0 {
            let union = NSUnionRange(token, range)
            if union != range {
                range = union
                widened = true
            }
        }
        guard range.length > 0 else { return .failure(EmailAIRefusal(message: "Select some words to rewrite.")) }

        var out = ""
        var blocks: [String: EmailMarkupAtom] = [:]
        var links: [String: EmailMarkupFrame] = [:]
        var common: [EmailMarkupFrame]?
        var partial = false
        var refusal: String?
        var openLink: (frame: EmailMarkupFrame, label: String)?
        func closeLink() {
            guard let link = openLink else { return }
            openLink = nil
            let href = link.frame.href ?? ""
            let written = markdownLink(link.label, href: href)
            if written != link.label { links[href] = link.frame }
            out += written
        }

        text.enumerateAttributes(in: range) { attrs, run, stop in
            let chunk = string.substring(with: run)
            if let atom = attrs[.emailAtom] as? EmailMarkupAtom, chunk.contains("\u{FFFC}") {
                guard let id = atom.aiBlockID, !id.isEmpty, run.length == 1 else {
                    refusal = "The selection includes \(atom.kind == .image ? "an image" : "markup") the AI can't rewrite. Select only the words around it."
                    stop.pointee = true
                    return
                }
                closeLink()
                blocks[id] = atom
                out += "[[ai:\(id)]]"
                return
            }
            let stack = (attrs[.emailInline] as? EmailMarkupStack)?.frames ?? []
            // Line ends carry no inline markup, so a run of only line ends says nothing about styling or links.
            let terminator = chunk.unicodeScalars.allSatisfy { $0 == "\n" || $0 == "\u{2029}" }
            if !terminator {
                let styling = stack.filter { $0.name != "a" }
                if let current = common {
                    let kept = current.filter { frame in styling.contains { $0.id == frame.id } }
                    if kept.count != current.count || styling.count != kept.count { partial = true }
                    common = kept
                } else {
                    common = styling
                }
            }
            let words = chunk.replacingOccurrences(of: "\u{FFFC}", with: "")
                .replacingOccurrences(of: "\n", with: "\n\n")
                .replacingOccurrences(of: "\u{2029}", with: "\n\n")
                .replacingOccurrences(of: "\u{2028}", with: "\n")
            if let frame = stack.last(where: { $0.name == "a" }), !terminator {
                if openLink?.frame.id == frame.id {
                    openLink?.label += words
                } else {
                    closeLink()
                    openLink = (frame, words)
                }
            } else {
                closeLink()
                out += words
            }
        }
        if let refusal { return .failure(EmailAIRefusal(message: refusal)) }
        closeLink()
        guard !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(EmailAIRefusal(message: "Select some words to rewrite."))
        }
        guard out.unicodeScalars.count <= textLimit else {
            return .failure(EmailAIRefusal(message: "The selection is longer than the 8,000 characters a rewrite takes. Select less."))
        }

        let stacks = EmailRichEditing.paragraphs(in: text, covering: range).map { EmailRichEditing.blocks(in: text, paragraph: $0) }
        return .success(EmailAIPassage(
            intent: .rewrite,
            anchor: EmailEditorAnchor(view: anchorView, revision: revision, range: range),
            text: out, context: draftContext(text, around: range), blocks: blocks, links: links,
            inline: common ?? [], paragraphs: stacks, partialStyling: partial, widened: widened, precedingCharacter: nil,
            defaultLeaf: defaultLeaf
        ))
    }

    private static func caret(_ text: NSAttributedString, at location: Int, view: ObjectIdentifier, revision: Int,
                              fallbackTyping: [NSAttributedString.Key: Any], defaultLeaf: String) -> EmailAIPassage {
        let string = text.string as NSString
        var at = location
        // Never inside a field or an AI token, nor between the halves of a composed character.
        for token in tokenRanges(in: string as String) where at > token.location && at < NSMaxRange(token) { at = NSMaxRange(token) }
        if at > 0, at < string.length { at = NSMaxRange(string.rangeOfComposedCharacterSequence(at: at - 1)) }
        let typing = EmailRichEditing.typingAttributes(in: text, at: at, fallback: fallbackTyping)
        let inline = ((typing[.emailInline] as? EmailMarkupStack)?.frames ?? []).filter { $0.name != "a" }
        let stack: [EmailMarkupFrame]
        if let paragraph = EmailRichEditing.paragraphs(in: text, covering: NSRange(location: at, length: 0)).first, paragraph.length > 0 {
            stack = EmailRichEditing.blocks(in: text, paragraph: paragraph)
        } else {
            stack = (typing[.emailBlocks] as? EmailMarkupStack)?.frames ?? []
        }
        let before = plainText(text, NSRange(location: 0, length: at))
        let window = before.unicodeScalars.count > writeContextWindow
            ? String(String.UnicodeScalarView(before.unicodeScalars.suffix(writeContextWindow))) : before
        return EmailAIPassage(
            intent: .write, anchor: EmailEditorAnchor(view: view, revision: revision, range: NSRange(location: at, length: 0)),
            text: "", context: window, blocks: [:], links: [:], inline: inline, paragraphs: [stack],
            partialStyling: false, widened: false, precedingCharacter: at > 0 ? string.character(at: at - 1) : nil,
            defaultLeaf: defaultLeaf
        )
    }

    /// The draft as the model reads it, a window around the passage when the whole is too long.
    private static func draftContext(_ text: NSAttributedString, around range: NSRange) -> String {
        let before = plainText(text, NSRange(location: 0, length: range.location))
        let after = plainText(text, NSRange(location: range.location, length: text.length - range.location))
        let all = before + after
        guard all.unicodeScalars.count > contextLimit else { return all }
        let head = before.unicodeScalars.suffix(contextLimit / 2)
        let tail = after.unicodeScalars.prefix(contextLimit - head.count)
        return String(String.UnicodeScalarView(head)) + String(String.UnicodeScalarView(tail))
    }

    /// Text as written, AI blocks as their token and other markup left out.
    static func plainText(_ text: NSAttributedString, _ range: NSRange) -> String {
        guard range.length > 0 else { return "" }
        var out = ""
        text.enumerateAttributes(in: range) { attrs, run, _ in
            if let atom = attrs[.emailAtom] as? EmailMarkupAtom {
                if let id = atom.aiBlockID { out += "[[ai:\(id)]]" }
                return
            }
            out += (text.string as NSString).substring(with: run)
        }
        return out.replacingOccurrences(of: "\u{FFFC}", with: "").replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
    }

    /// Fields (`{{…}}`) and AI tokens in a string, as UTF-16 ranges.
    static func tokenRanges(in string: String) -> [NSRange] {
        guard let regex = try? NSRegularExpression(pattern: #"\{\{[^{}\n]*\}\}|\[\[ai:[^\]\n]*\]\]"#) else { return [] }
        return regex.matches(in: string, range: NSRange(location: 0, length: (string as NSString).length)).map(\.range)
    }

    /// A link as markdown only when markdown reads back as the same link; otherwise its words.
    private static func markdownLink(_ label: String, href: String) -> String {
        if label.contains("]") || label.contains("\n") || href.isEmpty { return label }
        if href.rangeOfCharacter(from: CharacterSet(charactersIn: ")<> \t")) == nil { return "[\(label)](\(href))" }
        if href.contains(">") || href.contains("\n") { return label }
        return "[\(label)](<\(href)>)"
    }

    // MARK: Requests

    /// The /generation/write prompt, the draft before the caret trimmed from its start to fit the byte cap.
    static func writePrompt(_ instruction: String, passage: EmailAIPassage, mergeFields: Bool) -> Result<String, EmailAIRefusal> {
        var fixed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            + "\n\nYou are writing text to insert into an email draft at the cursor. Return ONLY the text to insert: no preamble, no subject line, no signature, no quotes around it. Match the draft's language and tone."
        if mergeFields {
            fixed += "\n\nThis is a campaign email template sent to many recipients. To personalize, use merge variables in Go-template form written EXACTLY, with the leading dot and double braces: {{.FirstName}}, {{.LastName}}, {{.Company}}, {{.Email}}, {{.Phone}}. Prefer a merge variable over a placeholder like [Name] or [Company]."
        }
        let header = "\n\nDraft so far up to the cursor:\n"
        guard fixed.utf8.count <= promptLimit else {
            return .failure(EmailAIRefusal(message: "Keep the instruction under about 7,000 bytes."))
        }
        var before = passage.context
        guard !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .success(fixed) }
        let budget = promptLimit - fixed.utf8.count - header.utf8.count
        guard budget > 0 else { return .success(fixed) }
        var scalars = before.unicodeScalars[...]
        var bytes = before.utf8.count
        while bytes > budget, let first = scalars.first {
            bytes -= String(first).utf8.count
            scalars = scalars.dropFirst()
        }
        before = String(String.UnicodeScalarView(scalars))
        return .success(before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fixed : fixed + header + before)
    }

    // MARK: Reading the answer back

    private static let fences = #"<<<(?:END_)?UNTRUSTED_CONTENT>>>"#
    private static let markdownDestination = #"(?:[^()\s]|\([^()\s]*\))+"#

    static func proposal(_ answer: String, for passage: EmailAIPassage, original: String) -> EmailAIProposal {
        var clean = answer.replacingOccurrences(of: fences, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\u{2029}", with: "\n\n")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
        var notes: [String] = []
        switch passage.intent {
        case .rewrite:
            clean = restoreEdges(original, clean)
        case .write:
            clean = clean.trimmingCharacters(in: .whitespacesAndNewlines)
            if let previous = passage.precedingCharacter, let scalar = Unicode.Scalar(previous),
               !CharacterSet.whitespacesAndNewlines.contains(scalar), previous != 0x2028, !clean.isEmpty { clean = " " + clean }
        }
        let built = build(clean, for: passage)
        notes += built.notes

        var refusal: String?
        if clean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            refusal = "The AI returned no text, so there is nothing to insert."
        } else if braces(clean).open != braces(clean).close, braces(original).open == braces(original).close {
            refusal = "The answer has a field with a missing brace, so it can't be inserted. Try again or refine it."
        }
        let before = fields(in: original), after = fields(in: clean)
        let removed = before.subtracting(after).sorted(), added = after.subtracting(before).sorted()
        if !removed.isEmpty { notes.append("Removes " + removed.joined(separator: ", ") + ".") }
        if !added.isEmpty { notes.append("Adds " + added.joined(separator: ", ") + ". Check each is a field your contacts have.") }
        let lost = passage.links.keys.filter { href in !built.hrefs.contains(href) }.sorted()
        if !lost.isEmpty { notes.append("Drops the link to " + lost.joined(separator: ", ") + ".") }
        if passage.partialStyling { notes.append("Bold, italic and other styling inside the selection isn't carried over. The paragraph's formatting stays.") }
        let unchanged = passage.intent == .rewrite && clean == original
        return EmailAIProposal(raw: answer, text: built.text, plain: clean, notes: notes, refusal: refusal, unchanged: unchanged)
    }

    /// Puts back the spaces and tabs around the original passage, since the model trims its answer.
    static func restoreEdges(_ original: String, _ edited: String) -> String {
        guard !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return original }
        let lead = original.prefix { $0 == " " || $0 == "\t" }
        let trail = String(original.reversed().prefix { $0 == " " || $0 == "\t" }.reversed())
        return String(lead) + edited.trimmingCharacters(in: .whitespacesAndNewlines) + trail
    }

    private static func braces(_ text: String) -> (open: Int, close: Int) {
        (text.components(separatedBy: "{{").count - 1, text.components(separatedBy: "}}").count - 1)
    }

    private static func fields(in text: String) -> Set<String> {
        let ns = text as NSString
        guard let regex = try? NSRegularExpression(pattern: #"\{\{[^{}\n]*\}\}"#) else { return [] }
        return Set(regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) })
    }

    /// Answer text to editor text: blank line = paragraph, newline = break, markdown links and AI tokens restored.
    private static func build(_ text: String, for passage: EmailAIPassage) -> (text: NSAttributedString, notes: [String], hrefs: Set<String>) {
        let out = NSMutableAttributedString(string: "")
        var notes: [String] = []
        var hrefs = Set<String>()
        var used = Set<String>()
        var dropped = false
        let pieces = text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\n")) }
        let scan = try? NSRegularExpression(pattern: #"\[\[ai:([A-Za-z0-9_-]{1,64})\]\]|\[([^\]\n]*)\]\((?:<([^>\n]*)>|("# + markdownDestination + #"))\)"#)
        var stacks: [[EmailMarkupFrame]] = []
        for index in pieces.indices {
            if index == 0 {
                stacks.append(passage.paragraphs.first ?? [])
            } else if index == pieces.count - 1, passage.paragraphs.count > 1 {
                stacks.append(passage.paragraphs.last ?? [])
            } else if index < passage.paragraphs.count - 1 {
                stacks.append(passage.paragraphs[index])
            } else {
                stacks.append(EmailRichEditing.blocksForNewParagraph(after: stacks.last ?? [], defaultLeaf: passage.defaultLeaf))
            }
        }
        for (index, piece) in pieces.enumerated() {
            let blocks = EmailMarkupStack(stacks[index])
            let plain: [NSAttributedString.Key: Any] = [.emailBlocks: blocks, .emailInline: EmailMarkupStack(passage.inline)]
            func words(_ s: String, _ attrs: [NSAttributedString.Key: Any]) {
                guard !s.isEmpty else { return }
                out.append(NSAttributedString(string: s.replacingOccurrences(of: "\n", with: "\u{2028}"), attributes: attrs))
            }
            let ns = piece as NSString
            var last = 0
            for match in scan?.matches(in: piece, range: NSRange(location: 0, length: ns.length)) ?? [] {
                words(ns.substring(with: NSRange(location: last, length: match.range.location - last)), plain)
                last = NSMaxRange(match.range)
                if match.range(at: 1).location != NSNotFound {
                    let id = ns.substring(with: match.range(at: 1))
                    if let atom = passage.blocks[id], !used.contains(id) {
                        used.insert(id)
                        var attrs = plain
                        attrs[.emailAtom] = atom
                        out.append(NSAttributedString(string: "\u{FFFC}", attributes: attrs))
                    } else {
                        // An AI token with no block behind it would send as literal text.
                        dropped = true
                    }
                    continue
                }
                let label = ns.substring(with: match.range(at: 2))
                let destinationRange = match.range(at: 3).location != NSNotFound ? match.range(at: 3) : match.range(at: 4)
                let destination = destinationRange.location != NSNotFound ? ns.substring(with: destinationRange) : ""
                guard let href = EmailLink.href(destination), !label.isEmpty else {
                    words(ns.substring(with: match.range), plain)
                    continue
                }
                hrefs.insert(href)
                var attrs = plain
                attrs[.emailInline] = EmailMarkupStack(passage.inline + [passage.links[href]?.cloned() ?? EmailLink.frame(href)])
                words(label, attrs)
            }
            words(ns.substring(from: last), plain)
            if index < pieces.count - 1 {
                out.append(NSAttributedString(string: "\n", attributes: [.emailBlocks: blocks, .emailInline: EmailMarkupStack.empty]))
            }
        }
        if dropped { notes.append("An AI block token the answer repeated or made up was left out.") }
        let removed = passage.blocks.keys.filter { !used.contains($0) }.compactMap { passage.blocks[$0]?.label }.sorted()
        if !removed.isEmpty { notes.append("Removes " + removed.joined(separator: ", ") + " from the email.") }
        return (out, notes, hrefs)
    }
}

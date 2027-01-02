import Foundation

/// Reads a pasted suppression list; mirrors web `suppressionInput.ts`. The server is still the authority on each entry.
struct SuppressionInput {
    enum Kind { case email, domain, invalid }

    let raw: String
    let value: String
    let kind: Kind

    /// What goes to the server: the bare address or host, or the entry as typed so the server can name what it skipped.
    var sent: String { kind == .invalid ? raw : value }

    static func parse(_ text: String) -> [SuppressionInput] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline)
            .flatMap { entries(in: Array($0)) }
            .map(classify)
            .filter { !$0.value.isEmpty && seen.insert($0.value).inserted }
    }

    // MARK: - Splitting

    private static let closers: [Character: Character] = ["\"": "\"", "(": ")", "<": ">"]

    /// The index of the character closing the one at `from`, or nil.
    private static func closing(_ line: [Character], _ from: Int) -> Int? {
        guard let close = closers[line[from]] else { return nil }
        var depth = 1, i = from + 1
        while i < line.count {
            if line[i] == "\\", close != ">" { i += 1 }
            else if line[i] == "(", close == ")" { depth += 1 }
            else if line[i] == close {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    /// Splits on commas, semicolons and tabs outside quotes, comments and angle brackets, and after each `<address>`.
    private static func split(_ line: [Character]) -> [[Character]] {
        var out: [[Character]] = [], current: [Character] = []
        // Openers with nothing closing them later on the line, so each is searched for once.
        var unclosed = Set<Character>()
        func flush() {
            let part = trimmed(current)
            if !part.isEmpty { out.append(part) }
            current = []
        }
        var i = 0
        while i < line.count {
            let char = line[i]
            if closers[char] != nil, !unclosed.contains(char) {
                if let end = closing(line, i) {
                    current += line[i...end]
                    let next = line[(end + 1)...].first { !$0.isWhitespace }
                    if char == "<", next != "(" { flush() }
                    i = end + 1
                    continue
                }
                unclosed.insert(char)
            }
            if char == "," || char == ";" || char == "\t" { flush() } else { current.append(char) }
            i += 1
        }
        flush()
        return out
    }

    private static func entries(in line: [Character]) -> [String] {
        split(line).flatMap { part -> [String] in
            // A spreadsheet cell copied with its quotes.
            if part.count > 2, part[0] == "\"", closing(part, 0) == part.count - 1 {
                return entries(in: Array(part[1..<(part.count - 1)]))
            }
            // Without a name to keep together, spaces separate entries too.
            if part.contains(where: { $0 == "<" || $0 == "(" || $0 == "\"" }) { return [String(part)] }
            return String(part).split(whereSeparator: \.isWhitespace).map(String.init)
        }
    }

    private static func trimmed(_ part: [Character]) -> [Character] {
        Array(String(part).trimmingCharacters(in: .whitespaces))
    }

    // MARK: - Classifying

    private static let host = #"(?:[\p{L}\p{M}\p{N}_-]+(?:\.[\p{L}\p{M}\p{N}_-]+)*|\[[0-9A-Za-z.:]+\])"#
    private static let atom = #"[^\s\p{Cc}\p{Cf}<>()\[\]",;:\\@.]+"#
    private static let domainPattern = regex(#"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$"#)
    private static let emailPattern = regex("^\(atom)(?:\\.\(atom))*@\(host)$")
    /// Addresses written inside a display name or a comment.
    private static let addressLike = regex(#"(?<![^\s<>()\[\]",;:\\@])[^\s<>()\[\]",;:\\@]+@"# + host)
    private static let namedPattern = regex(#"^([^<>]*)<\s*([^\s<>]+)\s*>"#)
    private static let plainName = regex(#"^(?:"(?:[^"\\]|\\.)*"|[^"]*)$"#)

    private static let encodedWord = regex(#"=\?([^?\s]+)\?([bBqQ])\?([^?\s]*)\?="#)

    private static func classify(_ raw: String) -> SuppressionInput {
        let bare = raw.hasPrefix("@") ? String(raw.dropFirst()) : raw
        let lower = folded(bare)
        let invalid = SuppressionInput(raw: raw, value: lower, kind: .invalid)
        guard bare.contains("@") else {
            return matches(domainPattern, lower) ? SuppressionInput(raw: raw, value: lower, kind: .domain) : invalid
        }
        let named = groups(namedPattern, bare)
        let mailbox = named?[0] ?? trimmedEnd(bare.prefix { $0 != "(" })
        let comment = Array(bare.dropFirst(mailbox.count).drop(while: \.isWhitespace))
        if let first = comment.first, first != "(" || closing(comment, 0) != comment.count - 1 { return invalid }
        let address = bareLocalPart(folded(named?[2] ?? mailbox))
        // A value naming a second address does not say which one to suppress.
        guard matches(emailPattern, address) else { return invalid }
        let target = unquoted(address)
        var texts = [lower]
        for label in [named?[1], String(comment)] {
            if let label, label.contains("=?") { texts.append(folded(decodeWords(label))) }
        }
        let others = texts.contains { all(addressLike, $0).contains { unquoted($0) != target } }
        if others { return invalid }
        if let name = named?[1], !matches(plainName, name.trimmingCharacters(in: .whitespaces)) { return invalid }
        return SuppressionInput(raw: raw, value: address, kind: .email)
    }

    /// Lowercases one character at a time as the server does, so both name the same address.
    private static func folded(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{130}", with: "i").lowercased()
    }

    /// `"jane"@acme.com` is jane@acme.com; quotes the address needs stay, and are refused.
    private static func bareLocalPart(_ address: String) -> String {
        address.replacingOccurrences(of: "^\"(\(atom)(?:\\.\(atom))*)\"(?=@)", with: "$1", options: .regularExpression)
    }

    private static func unquoted(_ address: String) -> String { String(address.drop { $0 == "'" }) }

    private static func trimmedEnd(_ text: Substring) -> String {
        var text = text
        while text.last?.isWhitespace == true { text.removeLast() }
        return String(text)
    }

    /// Encoded display names, read before they are dropped, so a second address in one is still seen.
    private static func decodeWords(_ text: String) -> String {
        let joined = text.replacingOccurrences(of: #"\?=\s+(?==\?)"#, with: "?=", options: .regularExpression)
                var out = joined
        for match in encodedWord.matches(in: joined, range: NSRange(joined.startIndex..., in: joined)).reversed() {
            guard let whole = Range(match.range, in: joined), let charset = Range(match.range(at: 1), in: joined),
                  let encoding = Range(match.range(at: 2), in: joined), let data = Range(match.range(at: 3), in: joined),
                  let bytes = joined[encoding].lowercased() == "b" ? Data(base64Encoded: String(joined[data])) : quoted(joined[data])
            else { continue }
            let latin = joined[charset].lowercased() == "iso-8859-1"
            out.replaceSubrange(whole, with: latin ? String(data: bytes, encoding: .isoLatin1) ?? "" : String(decoding: bytes, as: UTF8.self))
        }
        return out
    }

    private static func quoted(_ text: Substring) -> Data {
        var out = Data()
        let bytes = Array(text.utf8)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "="), i + 2 < bytes.count,
               let value = UInt8(String(decoding: bytes[(i + 1)...(i + 2)], as: UTF8.self), radix: 16) {
                out.append(value)
                i += 3
            } else {
                out.append(bytes[i] == UInt8(ascii: "_") ? 0x20 : bytes[i])
                i += 1
            }
        }
        return out
    }

    // MARK: - Regex

    /// Only ever given the literal patterns above.
    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern) }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func groups(_ regex: NSRegularExpression, _ text: String) -> [String]? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
    }

    private static func all(_ regex: NSRegularExpression, _ text: String) -> [String] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }
}

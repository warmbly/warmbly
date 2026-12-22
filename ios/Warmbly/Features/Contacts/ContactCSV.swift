import Foundation

/// Where a CSV column maps to. Categories/campaigns are applied uniformly on the
/// organize step (not per-column), so the per-column targets stay simple; any
/// non-standard column can land in the contact's custom fields.
enum ContactColumnTarget: String, CaseIterable, Hashable, Sendable {
    case ignore, email, firstName, lastName, company, phone, custom

    var label: String {
        switch self {
        case .ignore: "Ignore"
        case .email: "Email"
        case .firstName: "First name"
        case .lastName: "Last name"
        case .company: "Company"
        case .phone: "Phone"
        case .custom: "Custom field"
        }
    }

    /// A target only one column may hold.
    var isSingle: Bool { self != .ignore && self != .custom }
}

/// Why a file or a paste can't be added here, in words the member can act on.
struct ContactQuickAddIssue: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// A delimited file read for quick add: at most 2 MiB and 1,000 data rows, refused rather than clipped.
struct ContactCSV: Sendable {
    static let maxBytes = 2 * 1024 * 1024
    static let maxRows = 1000
    static let maxColumns = 100
    static let largeFileAdvice = "Close this, then use More > Import and export on the contacts list: it imports in the background, maps every column, including social profiles, and keeps a report of rows that failed."

    /// The first record, which is the header when `hasHeader`.
    var columns: [String]
    /// Every record after the first, as read; a short row is not padded.
    var rows: [[String]]
    var hasHeader: Bool
    /// The widest record, so a cell past the header is shown rather than lost.
    var width: Int
    /// "comma", "tab" or "semicolon", for the mapping page.
    var delimiterName: String

    /// Reads file bytes: UTF-8 only (a BOM is dropped), size checked before anything is decoded.
    static func read(_ data: Data) throws -> ContactCSV {
        guard data.count <= maxBytes else {
            throw ContactQuickAddIssue(message: "This file is over 2 MB, the most added here. \(largeFileAdvice)")
        }
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            throw ContactQuickAddIssue(message: "This file is saved as UTF-16. Export it again as “CSV UTF-8” and choose it here.")
        }
        if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            throw ContactQuickAddIssue(message: "This looks like a spreadsheet workbook, not a CSV. Save it as CSV UTF-8 and choose it again. Workbooks: \(largeFileAdvice)")
        }
        guard !bytes.contains(0), let text = String(data: Data(bytes), encoding: .utf8) else {
            throw ContactQuickAddIssue(message: "This file isn't UTF-8 text, so names could come out garbled. Export it again as “CSV UTF-8” and choose it here.")
        }
        return try parse(text)
    }

    /// Parses CSV/TSV text by Unicode scalar, so CRLF, quoted delimiters, quoted line breaks and doubled quotes read correctly.
    static func parse(_ text: String) throws -> ContactCSV {
        let scalars = Array(text.unicodeScalars)
        let delimiter = detectDelimiter(scalars)
        let quote: Unicode.Scalar = "\""
        let cr: Unicode.Scalar = "\r", lf: Unicode.Scalar = "\n"

        enum State { case fieldStart, unquoted, quoted, afterQuote }
        var state = State.fieldStart
        var records: [[String]] = []
        var record: [String] = []
        var field = String.UnicodeScalarView()
        var line = 1
        var recordLine = 1
        var dataRecords = 0

        func finishField() throws {
            record.append(String(field).trimmingCharacters(in: .whitespaces))
            field = String.UnicodeScalarView()
            if record.count > maxColumns {
                throw ContactQuickAddIssue(message: "Line \(recordLine) has more than \(maxColumns) columns, the most added here. \(largeFileAdvice)")
            }
        }
        func finishRecord() throws {
            try finishField()
            defer { record = [] }
            // A blank line carries nothing to add.
            guard record.count > 1 || !(record.first ?? "").isEmpty else { return }
            if !records.isEmpty { dataRecords += 1 }
            // The first record may be data too, so one past the limit is allowed until the header is known.
            if dataRecords > maxRows {
                throw ContactQuickAddIssue(message: "This file has more than \(maxRows.formatted()) rows, the most added here. \(largeFileAdvice)")
            }
            records.append(record)
        }

        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            switch state {
            case .fieldStart, .unquoted:
                if c == quote {
                    guard state == .fieldStart else {
                        throw ContactQuickAddIssue(message: "Line \(line) has a quote mark inside a field that isn't quoted. Put the whole field in quotes and double the inner quote (\"\"), then choose the file again.")
                    }
                    state = .quoted
                } else if c == delimiter {
                    try finishField()
                    state = .fieldStart
                } else if c == cr || c == lf {
                    if c == cr, i + 1 < scalars.count, scalars[i + 1] == lf { i += 1 }
                    try finishRecord()
                    line += 1
                    recordLine = line
                    state = .fieldStart
                } else {
                    field.append(c)
                    state = .unquoted
                }
            case .quoted:
                if c == quote {
                    if i + 1 < scalars.count, scalars[i + 1] == quote {
                        field.append(quote)
                        i += 1
                    } else {
                        state = .afterQuote
                    }
                } else {
                    if c == lf || (c == cr && !(i + 1 < scalars.count && scalars[i + 1] == lf)) { line += 1 }
                    field.append(c)
                }
            case .afterQuote:
                if c == delimiter {
                    try finishField()
                    state = .fieldStart
                } else if c == cr || c == lf {
                    if c == cr, i + 1 < scalars.count, scalars[i + 1] == lf { i += 1 }
                    try finishRecord()
                    line += 1
                    recordLine = line
                    state = .fieldStart
                } else if c != " " {
                    throw ContactQuickAddIssue(message: "Line \(line) has text after a closing quote. Quote the whole field, then choose the file again.")
                }
            }
            i += 1
        }
        if state == .quoted {
            throw ContactQuickAddIssue(message: "A quoted field starting on line \(recordLine) never closes. Check for a missing quote mark, then choose the file again.")
        }
        if state != .fieldStart || !record.isEmpty { try finishRecord() }

        guard let first = records.first else {
            throw ContactQuickAddIssue(message: "That file has no rows.")
        }
        let width = records.map(\.count).max() ?? 0
        // A first row holding an address is data, so a one-line file without a header still adds.
        let header = !first.contains { ComposeEmailAddress.isValid($0.lowercased()) }
        if !header, records.count > maxRows {
            throw ContactQuickAddIssue(message: "This file has more than \(maxRows.formatted()) rows, the most added here. \(largeFileAdvice)")
        }
        let name = delimiter == "\t" ? "tab" : delimiter == ";" ? "semicolon" : "comma"
        return ContactCSV(columns: first, rows: Array(records.dropFirst()), hasHeader: header, width: width, delimiterName: name)
    }

    /// The separator the first record uses outside quotes: tab, then comma, then semicolon.
    private static func detectDelimiter(_ scalars: [Unicode.Scalar]) -> Unicode.Scalar {
        var tabs = 0, commas = 0, semicolons = 0
        var inQuotes = false
        for c in scalars {
            if c == "\"" { inQuotes.toggle(); continue }
            if inQuotes { continue }
            if c == "\n" || c == "\r" { if tabs + commas + semicolons > 0 { break } else { continue } }
            if c == "\t" { tabs += 1 } else if c == "," { commas += 1 } else if c == ";" { semicolons += 1 }
        }
        if tabs > 0 { return "\t" }
        if commas > 0 { return "," }
        if semicolons > 0 { return ";" }
        return ","
    }

    /// Header names shown for each column (real header, or "Column N").
    func displayColumns() -> [String] {
        (0 ..< width).map { idx in
            guard hasHeader else { return "Column \(idx + 1)" }
            let name = idx < columns.count ? columns[idx] : ""
            return name.isEmpty ? "Column \(idx + 1) (no header)" : name
        }
    }

    /// The rows to actually import (all rows if the header line is data).
    var dataRows: [[String]] { hasHeader ? rows : ([columns] + rows) }

    /// The custom-field name a column would write, or nil without a usable header.
    func customName(_ idx: Int) -> String? {
        guard hasHeader, idx < columns.count else { return nil }
        let name = ContactFieldName.normalized(columns[idx])
        return name.isEmpty ? nil : name
    }

    /// Best guess from header names (or, without one, the column holding addresses); each single target goes to one column.
    func guessMapping() -> [ContactColumnTarget] {
        var taken = Set<ContactColumnTarget>()
        var out: [ContactColumnTarget] = []
        for idx in 0 ..< width {
            var guess: ContactColumnTarget = .ignore
            if hasHeader {
                let n = idx < columns.count ? columns[idx].lowercased() : ""
                if n.contains("email") || n.contains("e-mail") { guess = .email }
                else if n.contains("first") { guess = .firstName }
                else if n.contains("last") || n.contains("surname") { guess = .lastName }
                else if n.contains("company") || n.contains("organization") || n.contains("organisation") { guess = .company }
                else if n.contains("phone") || n.contains("mobile") || n.contains("tel") { guess = .phone }
                else if n == "name" || n == "full name" { guess = .firstName }
                else if let name = customName(idx), ContactFieldName.problem(name) == nil { guess = .custom }
            } else if dataRows.prefix(20).contains(where: { idx < $0.count && ComposeEmailAddress.isValid($0[idx].lowercased()) }) {
                guess = .email
            }
            if guess.isSingle, !taken.insert(guess).inserted {
                guess = hasHeader && customName(idx).map({ ContactFieldName.problem($0) == nil }) == true ? .custom : .ignore
            }
            out.append(guess)
        }
        return out
    }

    /// Why this mapping can't be added; nil when it can.
    func mappingProblem(_ mapping: [ContactColumnTarget]) -> String? {
        let names = displayColumns()
        let emails = mapping.indices.filter { mapping[$0] == .email }
        if emails.isEmpty { return "Set the column that holds email addresses to Email." }
        if emails.count > 1 { return "Only one column can be Email. Set the others to Ignore or Custom field." }
        for target in ContactColumnTarget.allCases where target.isSingle {
            let cols = mapping.indices.filter { mapping[$0] == target }
            if cols.count > 1 {
                return "“\(names[cols[0]])” and “\(names[cols[1]])” are both set to \(target.label). Keep one; set the other to Ignore or Custom field."
            }
        }
        var seen: [String: Int] = [:]
        for idx in mapping.indices where mapping[idx] == .custom {
            guard let name = customName(idx) else {
                return hasHeader
                    ? "“\(names[idx])” has no header to name its custom field. Set it to Ignore, or add a header."
                    : "Custom fields take their names from a header row. Turn on “First row is a header”, or set \(names[idx]) to Ignore."
            }
            if ContactFieldName.problem(name) != nil {
                return "“\(name)” can't be a custom field name. \(ContactFieldName.rules) Rename the header, or set it to Ignore."
            }
            if let other = seen[name.lowercased()] {
                return "“\(names[other])” and “\(names[idx])” would fill the same custom field. Keep one; set the other to Ignore."
            }
            seen[name.lowercased()] = idx
        }
        return nil
    }

    /// The rows that would be sent, and every row that wouldn't, counted so nothing is dropped unseen.
    func preview(_ mapping: [ContactColumnTarget]) -> ContactQuickAddPreview {
        var out = ContactQuickAddPreview()
        guard mappingProblem(mapping) == nil, let emailIdx = mapping.firstIndex(of: .email) else { return out }
        var seen = Set<String>()
        for row in dataRows {
            let raw = emailIdx < row.count ? row[emailIdx] : ""
            let address = raw.lowercased()
            guard !address.isEmpty else { out.missing += 1; continue }
            guard ComposeEmailAddress.isValid(address) else {
                out.invalid += 1
                if out.examples.count < 3 { out.examples.append(raw) }
                continue
            }
            guard seen.insert(address).inserted else { out.duplicates += 1; continue }
            var body = ContactCreateBody(email: address)
            var custom: [String: String] = [:]
            for (idx, target) in mapping.enumerated() where idx < row.count {
                let value = row[idx]
                guard !value.isEmpty else { continue }
                switch target {
                case .firstName: body.firstName = value
                case .lastName: body.lastName = value
                case .company: body.company = value
                case .phone: body.phone = value
                case .custom: if let name = customName(idx) { custom[name] = value }
                case .ignore, .email: break
                }
            }
            if !custom.isEmpty { body.customFields = custom }
            out.bodies.append(body)
        }
        return out
    }
}

/// What a paste or file will add, and what it leaves out and why.
struct ContactQuickAddPreview: Sendable {
    var bodies: [ContactCreateBody] = []
    /// Rows with an empty email cell.
    var missing = 0
    /// Rows or tokens that look like an address but aren't one.
    var invalid = 0
    /// Repeats of an address already in the list; the first copy is kept.
    var duplicates = 0
    /// Pasted words with no @, which can't be addresses.
    var words = 0
    /// A few of the refused values, to show.
    var examples: [String] = []

    var count: Int { bodies.count }

    /// One line on what isn't added; nil when everything is.
    var skippedSummary: String? {
        var parts: [String] = []
        if duplicates > 0 { parts.append("\(duplicates.formatted()) repeated") }
        if invalid > 0 { parts.append("\(invalid.formatted()) not a valid address") }
        if missing > 0 { parts.append("\(missing.formatted()) without an email") }
        if words > 0 { parts.append("\(words.formatted()) word\(words == 1 ? "" : "s") without an @") }
        guard !parts.isEmpty else { return nil }
        var line = "Skipped: " + parts.joined(separator: ", ") + "."
        if !examples.isEmpty { line += " For example: " + examples.map { "“\($0)”" }.joined(separator: ", ") + "." }
        return line
    }
}

/// A pasted list of addresses: split on whitespace, commas and semicolons, CRLF included.
enum ContactPasteList {
    static let maxBytes = ContactCSV.maxBytes

    static func parse(_ text: String) -> ContactQuickAddPreview {
        var out = ContactQuickAddPreview()
        var seen = Set<String>()
        let tokens = text.split { $0.isWhitespace || $0 == "," || $0 == ";" }
        for token in tokens {
            // "Jane <jane@acme.com>" leaves "<jane@acme.com>"; the brackets and quotes around an address go.
            let bare = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'()[]"))
            guard bare.contains("@") else {
                if !bare.isEmpty { out.words += 1 }
                continue
            }
            let address = bare.lowercased()
            guard ComposeEmailAddress.isValid(address) else {
                out.invalid += 1
                if out.examples.count < 3 { out.examples.append(bare) }
                continue
            }
            guard seen.insert(address).inserted else { out.duplicates += 1; continue }
            out.bodies.append(ContactCreateBody(email: address))
        }
        return out
    }

    /// Why this paste can't be added as it stands; nil when it can.
    static func problem(_ text: String, _ preview: ContactQuickAddPreview) -> String? {
        if text.utf8.count > maxBytes { return "That's more than 2 MB of text. Paste fewer, or use More > Import and export for big lists." }
        if preview.count > ContactCSV.maxRows {
            return "That's \(preview.count.formatted()) addresses; up to \(ContactCSV.maxRows.formatted()) can be added here. Paste fewer, or use More > Import and export."
        }
        return nil
    }
}

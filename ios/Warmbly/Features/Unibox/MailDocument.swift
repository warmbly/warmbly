import Foundation

/// The document a body renders in plus shared text helpers, mirroring web `EmailBody.tsx` and `lib/email/body.ts`.
enum MailDocument {
    // MARK: Policy

    private static let cspBase = "default-src 'none'; script-src 'none'; object-src 'none'; frame-src 'none'; "
        + "child-src 'none'; connect-src 'none'; base-uri 'none'; form-action 'none'"
    /// Inline (data:) images and fonts only: nothing leaves the device.
    private static let cspBlocked = cspBase + "; img-src data:; font-src data:; media-src 'none'; style-src 'unsafe-inline'"
    /// After "Load images": remote images only (img-src covers CSS backgrounds); everything else stays refused.
    private static let cspLoaded = cspBase
        + "; img-src data: https: http:; font-src data:; media-src 'none'; style-src 'unsafe-inline'"

    /// The full document; the policy comes first in the head so no message markup can precede or move it.
    static func build(html: String?, plain: String?, remote: Bool) -> String {
        let trimmedHTML = (html ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body: String
        let designed: Bool
        if !trimmedHTML.isEmpty {
            body = sanitize(trimmedHTML)
            designed = isDesigned(trimmedHTML)
        } else {
            body = plainToBody((plain ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
            designed = false
        }
        let csp = remote ? cspLoaded : cspBlocked
        return """
        <!doctype html><html><head>\
        <meta http-equiv="Content-Security-Policy" content="\(csp)">\
        <meta charset="utf-8">\
        <meta name="referrer" content="no-referrer">\
        <meta http-equiv="x-dns-prefetch-control" content="off">\
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">\
        <meta name="format-detection" content="telephone=no, date=no, address=no, email=no">\
        <style>\(css)\(designed ? designedDarkCSS : darkCSS)</style>\
        </head><body>\(body)</body></html>
        """
    }

    private static let css = """
    :root { color-scheme: light dark; }
    html, body { margin: 0; padding: 0; background: transparent; }
    body {
      font-family: -apple-system, system-ui, sans-serif;
      font-size: 15px; line-height: 1.5; color: #0F172A;
      word-break: break-word; overflow-wrap: anywhere;
      -webkit-text-size-adjust: 100%;
    }
    img { max-width: 100% !important; height: auto; border: 0; }
    table, div { box-sizing: border-box !important; max-width: 100% !important; min-width: 0 !important; }
    a { color: #0284C7; }
    blockquote { margin: 0.5em 0; padding-left: 12px; border-left: 2px solid #DDE4EC; color: #64748B; }
    pre { white-space: pre-wrap !important; overflow-wrap: anywhere !important; }
    html[data-wrap] body, html[data-wrap] body * { text-wrap: wrap !important; overflow-wrap: anywhere !important; }
    html[data-wq-hide] [data-warmbly-quote] { display: none !important; }
    """

    /// Unstyled mail reads in the app's dark colours.
    private static let darkCSS = """
    @media (prefers-color-scheme: dark) {
      body { color: #FAFAFA; }
      a { color: #38BDF8; }
      blockquote { border-left-color: #2E2E33; color: #A1A1AA; }
    }
    """

    /// Mail that sets its own colours was designed on white, so it keeps a light sheet in dark mode.
    private static let designedDarkCSS = """
    @media (prefers-color-scheme: dark) {
      :root { color-scheme: light; }
      html { background: #FFFFFF !important; border-radius: 10px; }
      body { padding: 12px !important; }
    }
    """

    private static let designedPattern = #"<style[\s>]|<[^>]*\s(?:bgcolor|color|text)\s*=|\b(?:background|color)\s*:"#

    static func isDesigned(_ body: String) -> Bool {
        body.range(of: designedPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: Sanitizing

    /// Removed even under the policy: scripts, frames, plugins, `<base>`, `<link>`, every `<meta>`, form wrappers and pings.
    private static let strippedPatterns = [
        #"<script\b[\s\S]*?</script\s*>"#,
        #"<script\b[^>]*>"#,
        #"<(?:iframe|frame|frameset|object|embed|applet|portal|base|link|meta|form)\b[^>]*>"#,
        #"</(?:iframe|frame|frameset|object|embed|applet|portal|form)\s*>"#,
        #"\sping\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)"#,
    ]

    static func sanitize(_ html: String) -> String {
        var cleaned = html
        for pattern in strippedPatterns {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return cleaned
    }

    /// Schemes a tapped link may open outside the app.
    static func isOpenable(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "https", "http": return !(url.host ?? "").isEmpty
        case "mailto", "tel": return true
        default: return false
        }
    }

    // MARK: Remote content

    private static let remoteAttribute = #"\b(?:src|srcset|background|poster)\s*=\s*["']?[^"'>]*?(?:https?:)?//"#
    private static let remoteCSS = #"url\(\s*["']?\s*(?:https?:)?//"#

    /// Whether the body references another host, so "Load images" may help; deliberately broad (fonts and media stay refused).
    static func hasRemoteContent(_ html: String?) -> Bool {
        guard let html, !html.isEmpty else { return false }
        return html.range(of: remoteAttribute, options: [.regularExpression, .caseInsensitive]) != nil
            || html.range(of: remoteCSS, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: Plain text

    static func escape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    /// `plainToDisplayHtml`: escaped, spaces kept, bare http(s) addresses linked, one `<br>` per line.
    static func plainToHTML(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let escaped = escape(text.replacingOccurrences(of: "\r\n", with: "\n"))
        var spaced = ""
        var run = 0
        for character in escaped {
            if character == " " { run += 1; continue }
            if run > 0 { spaced += String(repeating: "&nbsp;", count: run - 1) + " "; run = 0 }
            spaced.append(character)
        }
        if run > 0 { spaced += String(repeating: "&nbsp;", count: run - 1) + " " }
        var linked = ""
        var rest = Substring(spaced)
        while let match = rest.range(of: #"\bhttps?://[^\s<]+"#, options: .regularExpression) {
            linked += rest[rest.startIndex..<match.lowerBound]
            let (url, tail) = trimTrailingPunctuation(String(rest[match]))
            linked += url.isEmpty ? tail : "<a href=\"\(url)\">\(url)</a>\(tail)"
            rest = rest[match.upperBound...]
        }
        linked += rest
        return linked.replacingOccurrences(of: "\n", with: "<br />")
    }

    private static func trimTrailingPunctuation(_ url: String) -> (String, String) {
        var end = url.endIndex
        while end > url.startIndex {
            let previous = url.index(before: end)
            let character = url[previous]
            if ".,;:!?".contains(character) { end = previous; continue }
            if character == ")", !url[url.startIndex..<previous].contains("(") { end = previous; continue }
            break
        }
        return (String(url[url.startIndex..<end]), String(url[end...]))
    }

    private static func plainToBody(_ text: String) -> String {
        let split = splitQuote(text)
        guard let quote = split.quote else { return plainToHTML(text) }
        return plainToHTML(split.answer) + "<div data-warmbly-quote>" + plainToHTML(quote) + "</div>"
    }

    private static let attribution = #"^(?:On\b.{0,200}\bwrote:|-{2,}\s*(?:Original Message|Forwarded message)\s*-{2,})$"#

    /// Splits recognizable quoted history off a plain body. An ambiguous inline reply stays whole.
    static func splitQuote(_ text: String) -> (answer: String, quote: String?) {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        func trimmed(_ line: String) -> String { line.trimmingCharacters(in: .whitespaces) }
        guard let at = lines.firstIndex(where: {
            trimmed($0).range(of: attribution, options: .regularExpression) != nil || trimmed($0).hasPrefix(">")
        }), at > 0 else { return (text, nil) }
        let answer = lines[..<at].joined(separator: "\n")
        guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (text, nil) }
        if let quotedAt = lines[at...].firstIndex(where: { trimmed($0).hasPrefix(">") }),
           lines[quotedAt...].contains(where: { !trimmed($0).isEmpty && !trimmed($0).hasPrefix(">") }) {
            return (text, nil)
        }
        return (answer, lines[at...].joined(separator: "\n"))
    }

    /// Plain text with each safe address as a link, for the native text path.
    static func linked(_ text: String) -> AttributedString {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return AttributedString(text)
        }
        let source = text as NSString
        var result = AttributedString()
        var cursor = 0
        for match in detector.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            guard let url = match.url, isOpenable(url), match.range.location >= cursor else { continue }
            result += AttributedString(source.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            var link = AttributedString(source.substring(with: match.range))
            link[AttributeScopes.FoundationAttributes.LinkAttribute.self] = url
            result += link
            cursor = match.range.location + match.range.length
        }
        result += AttributedString(source.substring(from: cursor))
        return result
    }

    // MARK: Layout

    /// What the layout script found, in CSS pixels at the current zoom.
    struct Layout {
        var fit: CGFloat
        var actual: Bool
        var height: CGFloat
        var hasQuote: Bool

        init?(json: String) {
            guard let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let fit = (object["fit"] as? NSNumber)?.doubleValue,
                  let height = (object["height"] as? NSNumber)?.doubleValue else { return nil }
            self.fit = CGFloat(fit)
            self.height = CGFloat(height)
            actual = (object["actual"] as? Bool) ?? false
            hasQuote = (object["quote"] as? Bool) ?? false
        }
    }

    private static let quoteSelectors = [
        ".gmail_quote", ".gmail_quote_container", "blockquote[type=\\\"cite\\\"]", ".yahoo_quoted",
        ".moz-cite-prefix", "#divRplyFwdMsg", "#appendonsend", "[data-warmbly-quote]",
    ].joined(separator: ", ")

    /// The app's fixed layout script; only literal flags are interpolated, never message content. `decide` re-measures for fit or scroll.
    static func layoutScript(collapse: Bool, mode: MailBodySize, decide: Bool) -> String {
        let modeCode: Int
        switch mode {
        case .automatic: modeCode = 0
        case .fit: modeCode = 1
        case .actual: modeCode = 2
        }
        return """
        (function(collapse, mode, decide) {
          var d = document, h = d.documentElement, b = d.body;
          if (!h || !b) return "";
          if (!h.hasAttribute("data-wq-ready")) {
            h.setAttribute("data-wq-ready", "");
            var pins = {"margin": "0", "padding": "0", "width": "auto", "min-width": "0",
                        "height": "auto", "min-height": "0", "max-height": "none"};
            [h, b].forEach(function(root) {
              for (var key in pins) root.style.setProperty(key, pins[key], "important");
            });
            b.style.setProperty("display", "flow-root", "important");
            var quotes = [];
            b.querySelectorAll("\(quoteSelectors)").forEach(function(n) { quotes.push(n); });
            b.querySelectorAll(".moz-cite-prefix").forEach(function(m) {
              var n = m.nextElementSibling;
              if (n && n.tagName === "BLOCKQUOTE") quotes.push(n);
            });
            b.querySelectorAll("#divRplyFwdMsg, #appendonsend").forEach(function(m) {
              if (!m.parentNode) return;
              var tail = d.createElement("div");
              m.parentNode.insertBefore(tail, m);
              while (tail.nextSibling) tail.appendChild(tail.nextSibling);
              quotes.push(tail);
            });
            quotes.forEach(function(n) { n.setAttribute("data-warmbly-quote", ""); });
            var copy = b.cloneNode(true);
            copy.querySelectorAll("[data-warmbly-quote], script, style").forEach(function(n) { n.remove(); });
            var content = (copy.textContent || "").trim().length > 0 || !!copy.querySelector("img, hr");
            if (b.querySelector("[data-warmbly-quote]") && content) h.setAttribute("data-wq-has", "");
          }
          var has = h.hasAttribute("data-wq-has");
          if (has && collapse) h.setAttribute("data-wq-hide", ""); else h.removeAttribute("data-wq-hide");
          var fit = 1, actual = false;
          if (decide) {
            h.removeAttribute("data-wrap");
            h.style.removeProperty("max-width");
            var avail = h.clientWidth;
            var width = function() { return Math.max(avail, b.scrollWidth, h.scrollWidth); };
            var w = width();
            if (w > avail) { h.setAttribute("data-wrap", ""); w = width(); }
            fit = avail > 0 ? avail / w : 1;
            actual = fit < 0.999 && (mode === 2 || (mode === 0 && fit < 0.5));
            if (actual) h.style.setProperty("max-width", avail + "px", "important");
          }
          return JSON.stringify({fit: fit, actual: actual, height: b.scrollHeight, quote: has});
        })(\(collapse ? "true" : "false"), \(modeCode), \(decide ? "true" : "false"))
        """
    }
}

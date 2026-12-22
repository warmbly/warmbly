// Package mailquote writes the quote a reply carries in the shape Gmail writes it.
package mailquote

import (
	"context"
	"html"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/pkg/mailhtml"
)

// dateLayout is Gmail's reply attribution date.
const dateLayout = "Mon, Jan 2, 2006 at 3:04 PM"

// blockStyle is Gmail's quote bar, inline so every client draws it.
const blockStyle = "margin:0px 0px 0px 0.8ex;border-left:1px solid rgb(204,204,204);padding-left:1ex"

// bodyTag matches the <body> tags sanitizing keeps; nested, a parser would merge them onto the reply's body.
var bodyTag = regexp.MustCompile(`(?i)<(/?)body\b`)

// Attribution is the line above a quote: "On <date> <from> wrote:", read in loc.
func Attribution(from string, date time.Time, loc *time.Location) string {
	line := strings.TrimSpace(strings.TrimSpace(from) + " wrote:")
	if !date.IsZero() {
		if loc == nil {
			loc = time.UTC
		}
		line = "On " + date.In(loc).Format(dateLayout) + " " + line
	}
	return line
}

// Sender is a From value the way a mail client prints it: "Name <address>", or the bare address.
func Sender(name, address string) string {
	name, address = strings.TrimSpace(name), strings.TrimSpace(address)
	if name == "" || strings.EqualFold(name, address) {
		return address
	}
	return name + " <" + address + ">"
}

// Plain quotes body under the attribution with "> " lines; a line already quoted gains one more ">".
func Plain(attribution, body string) string {
	var p strings.Builder
	p.WriteString(attribution + "\n\n")
	for line := range strings.SplitSeq(strings.ReplaceAll(strings.TrimSpace(body), "\r\n", "\n"), "\n") {
		switch {
		case line == "":
			p.WriteString(">\n")
		case strings.HasPrefix(line, ">"):
			p.WriteString(">" + line + "\n")
		default:
			p.WriteString("> " + line + "\n")
		}
	}
	return strings.TrimRight(p.String(), "\n")
}

var plainQuoteMarker = regexp.MustCompile(`(?im)^[ \t]*(?:>|On .{1,500} wrote:|[-_]{2,}\s*(?:Original Message|Forwarded message)\s*[-_]{2,}|From: .+\r?\nSent: )`)

// HistoryText preserves the supplied text and recovers only history carried by the HTML alternative.
func HistoryText(plain, bodyHTML string) (string, bool) {
	plain = strings.TrimSpace(plain)
	if plainQuoteMarker.MatchString(plain) {
		return plain, true
	}
	rendered, quotes := mailhtml.PlainTextWithQuote(bodyHTML)
	if plain == "" {
		return rendered, len(quotes) > 0 || plainQuoteMarker.MatchString(rendered)
	}
	if len(quotes) == 0 {
		return plain, false
	}
	return appendMissingHistory(plain, quotes), true
}

func appendMissingHistory(plain string, quotes []string) string {
	// Some providers flatten quoted text without a prefix in the plain alternative.
	flat := func(s string) string { return " " + strings.Join(strings.Fields(s), " ") + " " }
	remaining := flat(plain)
	lines := "\n" + strings.ReplaceAll(plain, "\r\n", "\n")
	var missing strings.Builder
	for _, block := range quotes {
		key := flat(block)
		// Match each occurrence once, in order, even when two people wrote the same thing.
		if at := strings.Index(remaining, key); at >= 0 {
			remaining = remaining[at+len(key)-1:]
			continue
		}
		first, _, _ := strings.Cut(block, "\n")
		if at := strings.LastIndex(lines, "\n"+first); at >= 0 {
			suffix := lines[at+1:]
			if rest, ok := strings.CutPrefix(block, suffix+"\n"); ok && strings.HasSuffix(remaining, flat(suffix)) {
				block = strings.TrimSpace(rest)
				remaining = ""
			}
		}
		missing.WriteString("\n\n")
		missing.WriteString(block)
	}
	return plain + missing.String()
}

// Parent is the text of an earlier message missing from the quoted body.
type Parent struct {
	Attribution string
	BodyPlain   string
}

// Reply nests any missing parents under the selected message, nearest parent first.
func Reply(attribution, bodyHTML, bodyPlain string, parents ...Parent) (htmlBody, plain string) {
	bodyPlain = strings.TrimSpace(bodyPlain)
	if bodyPlain == "" {
		bodyPlain = mailhtml.ToPlainText(bodyHTML)
	}
	// Inlined before sanitizing, which drops <style>, so the original keeps its look.
	quotedHTML := bodyTag.ReplaceAllString(mailhtml.Sanitize(mailhtml.InlineCSS(bodyHTML)), "<${1}div")
	if strings.TrimSpace(quotedHTML) == "" {
		quotedHTML = mailhtml.FromText(bodyPlain)
	}
	if len(parents) > 0 {
		var nestedHTML, nestedPlain string
		for i := len(parents) - 1; i >= 0; i-- {
			parent := parents[i]
			nestedHTML = block(parent.Attribution, mailhtml.FromText(parent.BodyPlain)+nestedHTML)
			nestedPlain = Plain(parent.Attribution, parent.BodyPlain+"\n\n"+nestedPlain)
		}
		quotedHTML += nestedHTML
		bodyPlain += "\n\n" + nestedPlain
	}
	return block(attribution, quotedHTML), Plain(attribution, bodyPlain)
}

func block(attribution, quotedHTML string) string {
	var h strings.Builder
	h.WriteString(`<div class="gmail_quote gmail_quote_container"><div dir="ltr" class="gmail_attr">`)
	h.WriteString(html.EscapeString(attribution) + "<br></div>")
	h.WriteString(`<blockquote class="gmail_quote" style="` + blockStyle + `">` + quotedHTML + "</blockquote></div>")
	return h.String()
}

// clickTicket matches a click ticket on any host; the destination callback decides whether the host is Warmbly's.
var clickTicket = regexp.MustCompile(`https?://([^\s"'<>/]+)/c/([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})`)

// maxTickets bounds the ticket lookups one quote can cost.
const maxTickets = 64

// Untrack swaps click tickets in quoted mail back to their destinations, so a click
// on the quote is not credited to the send it came from. Tickets it cannot resolve
// stay, and complete reports whether every ticket-shaped link was resolved.
func Untrack(ctx context.Context, htmlBody, plain string, destination func(ctx context.Context, host string, id uuid.UUID) string) (outHTML, outPlain string, complete bool) {
	matches := clickTicket.FindAllStringSubmatch(htmlBody+"\n"+plain, -1)
	if destination == nil {
		return htmlBody, plain, len(matches) == 0
	}
	complete = true
	dest := map[string]string{}
	for _, m := range matches {
		if _, seen := dest[m[0]]; seen {
			continue
		}
		if len(dest) >= maxTickets {
			complete = false
			break
		}
		dest[m[0]] = ""
		id, err := uuid.Parse(m[2])
		if err != nil {
			complete = false
			continue
		}
		to := destination(ctx, m[1], id)
		if u, err := url.Parse(to); to != "" && err == nil && (u.Scheme == "http" || u.Scheme == "https") {
			dest[m[0]] = to
		} else {
			complete = false
		}
	}
	for ticket, to := range dest {
		if to == "" {
			continue
		}
		htmlBody = strings.ReplaceAll(htmlBody, ticket, html.EscapeString(to))
		plain = strings.ReplaceAll(plain, ticket, to)
	}
	// A destination that is itself a ticket would still credit a click to a send.
	if complete && clickTicket.MatchString(htmlBody+"\n"+plain) {
		complete = false
	}
	return htmlBody, plain, complete
}

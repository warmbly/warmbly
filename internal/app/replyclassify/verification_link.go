package replyclassify

import (
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"golang.org/x/net/html"
	"golang.org/x/net/idna"
)

const maxVerificationURLLen = 2048

var (
	ignoredLinkPath = regexp.MustCompile(`(?:unsubscribe|opt-?out|/(?:privacy|terms|products|blog|pricing|help|docs)(?:/|$)|\.(?:png|jpe?g|gif|webp|svg|ico|css|js|pdf)$)`)
	opaquePath      = regexp.MustCompile(`^/[a-z][0-9]{1,5}$`)
	plainURLRe      = regexp.MustCompile(`(?i)\bhttps?://[^\s<>"']+`)
	linkPath        = regexp.MustCompile(`(?i)(?:^|[/_-])(?:verif(?:y|ication|icar|ier|izieren)|validate|validation|confirm(?:ation)?|challenge|allowlist|whitelist|invitation|unblock|release|guest|spampool)(?:$|[/_-]|\.html?$)`)
	messageKey      = regexp.MustCompile(`(?i)(?:^|&)(?:id|token|ticket|key|uid|hash|code|invitation|tc|c)=[^&]+`)
	hostLabel       = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$`)
	publicSuffix    = regexp.MustCompile(`^(?:[a-z]{2,63}|xn--[a-z0-9-]+)$`)
)

// VerificationText keeps the selected link with its unquoted MIME alternatives.
func VerificationText(plain, rawHTML string) string {
	plain = StripQuoted(plain, optOutLanguages...)
	if rawHTML == "" {
		return plain
	}
	rendered := StripQuoted(verificationHTML(rawHTML), optOutLanguages...)
	if rendered == plain && plain != "" {
		return plain
	}
	// Do not copy every HTML link into the worker event.
	link := verificationLink(plain + "\n" + rendered)
	body := mergeVerificationWording(verificationWording(plain), verificationWording(rendered))
	if link != "" {
		if body != "" {
			body += "\n<" + link + ">"
		} else {
			body = "<" + link + ">"
		}
	}
	return body
}

// mergeVerificationWording drops duplicate prose across text/plain and text/html
// while preserving genuinely distinct MIME alternatives.
func mergeVerificationWording(plain, rendered string) string {
	switch {
	case plain == "":
		return rendered
	case rendered == "":
		return plain
	}
	np, nr := normalizeSpaces(plain), normalizeSpaces(rendered)
	switch {
	case np == nr:
		return plain
	case strings.Contains(nr, np):
		return rendered
	case strings.Contains(np, nr):
		return plain
	default:
		return plain + "\n" + rendered
	}
}

func normalizeSpaces(s string) string {
	return strings.Join(strings.Fields(s), " ")
}

// Remove the angle brackets around extracted hrefs, including markers from older workers.
func verificationWording(body string) string {
	return strings.TrimSpace(strings.ReplaceAll(plainURLRe.ReplaceAllString(body, " "), "< >", " "))
}

func (in Input) verificationBody() string {
	if in.VerificationText != "" {
		return in.VerificationText
	}
	return VerificationText(in.BodyText, in.BodyHTML)
}

// VerificationWording gives model questions the unquoted MIME alternatives without the action URL.
func (in Input) VerificationWording() string {
	return verificationWording(in.verificationBody())
}

func quoteContainer(t html.Token) bool {
	if t.Data == "blockquote" {
		return true
	}
	for _, a := range t.Attr {
		if a.Key != "id" && a.Key != "class" {
			continue
		}
		for _, value := range strings.Fields(strings.ToLower(a.Val)) {
			switch value {
			case "gmail_quote", "gmail_attr", "divrplyfwdmsg", "appendonsend", "yahoo_quoted", "moz-cite-prefix", "protonmail_quote", "outlookmessageheader":
				return true
			}
		}
	}
	return false
}

func verificationHTML(raw string) string {
	z := html.NewTokenizer(strings.NewReader(raw))
	var out strings.Builder
	const maxBytes = 16 << 10
	inAnchor := false
	for out.Len() < maxBytes {
		switch tt := z.Next(); tt {
		case html.ErrorToken:
			return out.String()
		case html.TextToken:
			text := string(z.Text())
			if inAnchor {
				text = plainURLRe.ReplaceAllString(text, " ")
			}
			if len(text) > maxBytes-out.Len() {
				return out.String()
			}
			out.WriteString(text)
		case html.EndTagToken:
			if name, _ := z.TagName(); string(name) == "a" {
				inAnchor = false
			}
		case html.StartTagToken, html.SelfClosingTagToken:
			selfClosing := tt == html.SelfClosingTagToken
			t := z.Token()
			if quoteContainer(t) {
				return out.String()
			}
			switch t.Data {
			case "script", "style", "title":
				if !selfClosing {
					z.Next()
				}
			case "br", "p", "div", "tr", "li", "hr":
				out.WriteByte('\n')
			case "a":
				if !selfClosing {
					inAnchor = true
				}
				for _, a := range t.Attr {
					if a.Key == "href" {
						if link := SanitizeVerificationURL(a.Val); link != "" && len(link)+4 <= maxBytes-out.Len() {
							out.WriteString(" <" + link + "> ")
						}
						break
					}
				}
			}
		}
	}
	return out.String()
}

func verificationLink(body string) string {
	best, score := "", 0
	for _, loc := range plainURLRe.FindAllStringIndex(body, 64) {
		raw := body[loc[0]:loc[1]]
		if loc[0] == 0 || body[loc[0]-1] != '<' || loc[1] >= len(body) || body[loc[1]] != '>' {
			raw = strings.TrimRight(raw, ".,;:)]}。；，！？")
		}
		clean := SanitizeVerificationURL(raw)
		if clean == "" {
			continue
		}
		u, _ := url.Parse(clean)
		path := strings.ToLower(u.Path)
		if ignoredLinkPath.MatchString(path) {
			continue
		}
		rank := 0
		if linkPath.MatchString(path) {
			rank = 2
		}
		if messageKey.MatchString(u.RawQuery) {
			if rank > 0 {
				rank++
			} else if path == "" || path == "/" || opaquePath.MatchString(path) {
				rank = 1
			}
		}
		if rank > score {
			best, score = clean, rank
		}
	}
	return best
}

// Only conventional DNS names are offered for manual navigation. Never fetch the URL.
func SanitizeVerificationURL(raw string) string {
	s := strings.TrimSpace(raw)
	if strings.HasPrefix(s, "<") {
		s = strings.TrimSuffix(strings.TrimRight(s[1:], ".,;:"), ">")
	}
	if s == "" || !utf8.ValidString(s) || len(s) > maxVerificationURLLen || strings.ContainsAny(s, "\\<>\"") ||
		strings.IndexFunc(s, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) || unicode.Is(unicode.Cf, r) }) >= 0 {
		return ""
	}
	u, err := url.Parse(s)
	if err != nil || u.User != nil || (u.Scheme != "https" && u.Scheme != "http") || strings.HasSuffix(u.Host, ":") {
		return ""
	}
	host, err := idna.Lookup.ToASCII(u.Hostname())
	if err != nil {
		return ""
	}
	port := u.Port()
	u.Host = host
	if port != "" {
		if n, err := strconv.ParseUint(port, 10, 16); err != nil || n == 0 {
			return ""
		}
		u.Host += ":" + port
	}
	labels := strings.Split(host, ".")
	if len(host) > 253 || len(labels) < 2 || !publicSuffix.MatchString(labels[len(labels)-1]) {
		return ""
	}
	switch labels[len(labels)-1] {
	case "localhost", "local", "internal", "lan", "home", "arpa", "invalid", "onion":
		return ""
	}
	for _, label := range labels {
		if !hostLabel.MatchString(label) {
			return ""
		}
	}
	clean := u.String()
	if len(clean) > maxVerificationURLLen {
		return ""
	}
	return clean
}

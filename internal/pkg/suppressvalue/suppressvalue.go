// Package suppressvalue reads one suppression list value into the exact form
// the send gates compare against: a bare lowercase address, or a bare host.
package suppressvalue

import (
	"io"
	"mime"
	"net/mail"
	"regexp"
	"strings"
	"unicode"

	"github.com/warmbly/warmbly/internal/models"
)

// maxAddress bounds a stored address, which is also an index key.
const maxAddress = 320

const mailboxHost = `(?:[\p{L}\p{M}\p{N}_-]+(?:\.[\p{L}\p{M}\p{N}_-]+)*|\[[0-9A-Za-z.:]+\])`

var (
	// domain matches a bare host ("acme.com", "mail.acme.co.uk").
	domain = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$`)
	// mailDomain is looser than domain: an address may use an internal or non-ASCII host.
	mailDomain = regexp.MustCompile(`^` + mailboxHost + `$`)
	// addressLike finds addresses written inside a display name or a comment.
	addressLike = regexp.MustCompile(`[^\s<>()\[\]",;:\\@]+@` + mailboxHost)
)

// A display name in an unknown charset is dropped anyway, so it never fails the address.
var parser = mail.AddressParser{WordDecoder: &mime.WordDecoder{
	CharsetReader: func(_ string, r io.Reader) (io.Reader, error) { return r, nil },
}}

// Parse reads a domain ("acme.com" or "@acme.com") or exactly one mailbox,
// dropping its display name. ok is false for anything else, including a value
// that names two different addresses.
func Parse(raw string) (value string, kind models.SuppressionKind, ok bool) {
	raw = strings.TrimPrefix(strings.TrimSpace(raw), "@")
	if !strings.Contains(raw, "@") {
		value = strings.ToLower(raw)
		return value, models.SuppressionKindDomain, domain.MatchString(value)
	}
	value, ok = address(raw)
	return value, models.SuppressionKindEmail, ok
}

func address(raw string) (string, bool) {
	a, err := parser.Parse(raw)
	if err != nil {
		return "", false
	}
	// Groups do not nest, so this refuses a value that is itself a group.
	if group, err := parser.ParseList("g:" + raw + ";"); err != nil || len(group) != 1 {
		return "", false
	}
	addr := a.Address
	if len(addr) > maxAddress || strings.ContainsFunc(addr, unprintable) {
		return "", false
	}
	// An address that needs quoting has no bare form the send gates could match.
	if again, err := parser.Parse(addr); err != nil || again.Address != addr {
		return "", false
	}
	if !mailDomain.MatchString(addr[strings.LastIndex(addr, "@")+1:]) {
		return "", false
	}
	addr = strings.ToLower(addr)
	for _, text := range []string{raw, a.Name} {
		for _, other := range addressLike.FindAllString(text, -1) {
			// Outlook writes 'jane@acme.com' as the name of jane@acme.com.
			if strings.TrimLeft(strings.ToLower(other), "'") != strings.TrimLeft(addr, "'") {
				return "", false
			}
		}
	}
	return addr, true
}

func unprintable(r rune) bool {
	return unicode.IsSpace(r) || unicode.In(r, unicode.Cc, unicode.Cf)
}

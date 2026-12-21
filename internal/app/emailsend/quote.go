package emailsend

import (
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailquote"
)

// renderQuoted renders the message a reply quotes in the shape Gmail writes.
func renderQuoted(m *models.ForwardedMessage, loc *time.Location) (htmlBody, plain string) {
	return mailquote.Reply(mailquote.Attribution(strings.Join(m.From, ", "), m.Date, loc), m.BodyHTML, m.BodyPlain)
}

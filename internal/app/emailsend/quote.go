package emailsend

import (
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailquote"
)

// renderQuoted renders the message a reply quotes in the shape Gmail writes.
func renderQuoted(m *models.ForwardedMessage, history []models.ReplyHistoryMessage, loc *time.Location) (htmlBody, plain string) {
	parents := make([]mailquote.Parent, len(history))
	for i, entry := range history {
		parents[i] = mailquote.Parent{Attribution: mailquote.Attribution(entry.From, entry.Date, loc), BodyPlain: entry.BodyPlain}
	}
	return mailquote.Reply(mailquote.Attribution(strings.Join(m.From, ", "), m.Date, loc), m.BodyHTML, m.BodyPlain, parents...)
}

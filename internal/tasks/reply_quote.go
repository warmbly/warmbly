package tasks

import (
	"context"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
	"github.com/warmbly/warmbly/internal/pkg/mailquote"
	"github.com/warmbly/warmbly/internal/repository"
)

// zoneOf is a clock zone by name, UTC when unset or unknown.
func zoneOf(name string) *time.Location {
	if name != "" {
		if loc, err := time.LoadLocation(name); err == nil {
			return loc
		}
	}
	return time.UTC
}

// quoteThreadParent appends the synced Sent copy of the email a follow-up answers, as a mail
// client quotes it. Without one (not synced, body not stored, or a recipient the original did not reach) the follow-up goes out on its own.
func (s *tasksService) quoteThreadParent(ctx context.Context, orgID, contactID uuid.UUID, parent *repository.ThreadParent, account *Email, recipients []string, bodyHTML, bodyPlain string) (string, string) {
	if s.sentCopies == nil || parent == nil || parent.TaskID == uuid.Nil || account == nil {
		return bodyHTML, bodyPlain
	}
	src, err := s.sentCopies.CampaignSentCopy(ctx, orgID, contactID, parent.TaskID)
	if err != nil {
		log.Warn().Err(err).Str("task_id", parent.TaskID.String()).Msg("Could not read the email this follow-up answers; sending it unquoted")
		return bodyHTML, bodyPlain
	}
	if src == nil || !reachedAll(src, recipients) {
		return bodyHTML, bodyPlain
	}
	attribution := mailquote.Attribution(strings.Join(src.From, ", "), src.Date, zoneOf(account.ClockTimezone()))
	quotedHTML, quotedPlain := mailquote.Reply(attribution, src.BodyHTML, src.BodyPlain)
	quotedHTML, quotedPlain = mailquote.Untrack(ctx, quotedHTML, quotedPlain, s.ticketDestination)
	// Each part quotes only under a reply written in it, so a text-only send stays text-only.
	if strings.TrimSpace(bodyHTML) == "" {
		quotedHTML = ""
	}
	if strings.TrimSpace(bodyPlain) == "" {
		quotedPlain = ""
	}
	return AppendForwarded(bodyHTML, bodyPlain, quotedHTML, quotedPlain)
}

// ticketDestination is where a click ticket leads, "" when unknown.
func (s *tasksService) ticketDestination(ctx context.Context, id uuid.UUID) string {
	if s.trackedLinkRepo == nil {
		return ""
	}
	link, err := s.trackedLinkRepo.GetByID(ctx, id)
	if err != nil || link == nil {
		return ""
	}
	return link.Destination
}

// warmupQuote is the history a warmup reply carries quoted underneath, rebuilt turn by turn from
// the conversation it continues and nested the way a mail client nests it. "" sends the reply
// alone: a turn that cannot be rebuilt exactly as it was sent is never approximated.
func (s *tasksService) warmupQuote(ctx context.Context, lineage repository.WarmupLineageRepository, taskID uuid.UUID, c *repository.WarmupReplyCandidate, account Email) string {
	if c == nil {
		return ""
	}
	chain, err := lineage.WarmupQuoteChain(ctx, taskID)
	if err != nil || len(chain) == 0 || chain[0].Turn != c.ConversationTurn || chain[len(chain)-1].QuotedParent {
		return ""
	}
	var conv Conversation
	if c.ContentSource != models.WarmupContentSourceCampaign {
		if conv, err = s.diagnosticSource(ctx, c); err != nil {
			return ""
		}
	}
	texts := make([]string, len(chain))
	for i, turn := range chain {
		text, ok := warmupTurnText(conv, c, turn)
		if !ok {
			return ""
		}
		texts[i] = text
	}
	quote := ""
	for i := len(chain) - 1; i >= 0; i-- {
		// Each attribution was written by whoever quoted that turn, in their mailbox's clock.
		zone := account.ClockTimezone()
		if i > 0 {
			zone = chain[i-1].SenderZone
		}
		body := texts[i]
		if quote != "" {
			body += "\n\n" + quote
		}
		quote = mailquote.Plain(mailquote.Attribution(mailquote.Sender(chain[i].SenderName, chain[i].SenderEmail), chain[i].SentAt, zoneOf(zone)), body)
	}
	return quote
}

// warmupTurnText is one turn of a warmup thread as its sender wrote it.
func warmupTurnText(conv Conversation, c *repository.WarmupReplyCandidate, turn repository.WarmupQuotedTurn) (string, bool) {
	sender := models.Email{Name: turn.SenderName, Email: turn.SenderEmail}
	if c.ContentSource == models.WarmupContentSourceCampaign {
		// The opening is campaign copy, whose spintax and tracking were drawn for that one send.
		if turn.Turn < 1 {
			return "", false
		}
		line, ok := prospectLine(threadRoot(c), turn.Turn)
		if !ok {
			return "", false
		}
		signature := sender.Name
		if signature == "" {
			signature = sender.Email
		}
		text, err := generation.RenderCanonicalTurn(line, signature)
		return text, err == nil
	}
	if turn.Turn == 0 {
		text := GenerateConversationOpeningEmail(conv, sender)
		return text, text != ""
	}
	return GenerateConversationReplyEmail(conv, sender, turn.Turn)
}

// reachedAll reports whether every recipient was on the original's To, Cc or Bcc, so a quote never reaches someone new.
func reachedAll(src *models.ForwardedMessage, recipients []string) bool {
	reached := map[string]bool{}
	for _, a := range append(append(append([]string{}, src.To...), src.CC...), src.BCC...) {
		reached[strings.ToLower(mailhdr.Bare(a))] = true
	}
	for _, a := range recipients {
		if bare := strings.ToLower(mailhdr.Bare(a)); bare != "" && !reached[bare] {
			return false
		}
	}
	return true
}

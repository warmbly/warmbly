package unibox

import (
	"context"
	"strings"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/mailquote"
)

// Bound the extra body reads and text added to the selected message.
const (
	MaxReplyParents = 11
	maxHistoryBytes = 48_000
)

// ReplyHistory follows only direct parents in the selected mailbox. Preview and send use the same walk.
func (s *uniboxService) ReplyHistory(ctx context.Context, orgID uuid.UUID, source *models.ForwardedMessage) *models.ReplyHistory {
	out := &models.ReplyHistory{Messages: []models.ReplyHistoryMessage{}}
	if source.ThreadID == "" || strings.TrimSpace(strings.Join(source.InReplyTo, "")) == "" {
		return out
	}
	if _, quoted := mailquote.HistoryText(source.BodyPlain, source.BodyHTML); quoted {
		return out
	}

	remaining := maxHistoryBytes
	child := source
	for {
		if len(out.Messages) == MaxReplyParents || remaining <= len("…") {
			out.Notice = "limited"
			break
		}
		parent, err := s.uniboxRepository.ReplyParentID(ctx, orgID, child)
		if err != nil {
			errs.CaptureException(err)
			out.Notice = "unavailable"
			break
		}
		if parent == uuid.Nil {
			out.Notice = "unlinked"
			break
		}
		msg, complete, xerr := s.ReplyQuoteSource(ctx, orgID, parent)
		if xerr != nil || !complete || msg.ID != parent || msg.EmailID != source.EmailID || msg.ThreadID != source.ThreadID || msg.Folder == models.FolderDrafts {
			out.Notice = "unavailable"
			break
		}
		body, quoted := mailquote.HistoryText(msg.BodyPlain, msg.BodyHTML)
		body = strings.TrimSpace(strings.ReplaceAll(body, "\x00", ""))
		if body == "" {
			out.Notice = "unavailable"
			break
		}
		from := strings.Join(msg.From, ", ")
		remaining -= len(from)
		if remaining <= len("…") {
			out.Notice = "limited"
			break
		}
		if len(body) > remaining {
			end := remaining - len("…")
			for end > 0 && !utf8.RuneStart(body[end]) {
				end--
			}
			body = body[:end] + "…"
			out.Notice = "limited"
		}
		out.Messages = append(out.Messages, models.ReplyHistoryMessage{
			ID: msg.ID, From: from, Date: msg.Date, BodyPlain: body,
		})
		remaining -= len(body)
		if quoted || out.Notice != "" || strings.TrimSpace(strings.Join(msg.InReplyTo, "")) == "" {
			break
		}
		child = msg
	}
	return out
}

package unibox

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/repository"
)

// ForwardSource reads a message for a forward or a reply quote. Org-scoped like GetByID, but
// it leaves the read state alone: forwarding or quoting is not reading.
func (s *uniboxService) ForwardSource(ctx context.Context, orgID, id uuid.UUID) (*models.ForwardedMessage, *errx.Error) {
	out, _, xerr := s.forwardSource(ctx, orgID, id)
	return out, xerr
}

// ReplyQuoteSource is ForwardSource for a reply's quote, with whether the whole body is stored.
// A reply never quotes a preview as if it were the message.
func (s *uniboxService) ReplyQuoteSource(ctx context.Context, orgID, id uuid.UUID) (*models.ForwardedMessage, bool, *errx.Error) {
	out, truncated, xerr := s.forwardSource(ctx, orgID, id)
	return out, !truncated, xerr
}

// CampaignSentCopy is the mailbox's synced Sent copy of a campaign send, for the follow-up that
// quotes it. nil when the copy has not synced or its body is not stored: a preview is never quoted.
func (s *uniboxService) CampaignSentCopy(ctx context.Context, orgID, contactID, taskID uuid.UUID) (*models.ForwardedMessage, error) {
	id, err := s.uniboxRepository.ContactSentMessageID(ctx, orgID, models.ContactEmailLookup{ContactID: contactID, TaskID: taskID})
	if errors.Is(err, repository.ErrEmailNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	out, truncated, xerr := s.forwardSource(ctx, orgID, id)
	if xerr != nil {
		return nil, xerr
	}
	if truncated {
		return nil, nil
	}
	return out, nil
}

func (s *uniboxService) forwardSource(ctx context.Context, orgID, id uuid.UUID) (*models.ForwardedMessage, bool, *errx.Error) {
	msg, ownerID, err := s.uniboxRepository.GetByIDForOrg(ctx, orgID, id)
	if err != nil {
		if errors.Is(err, repository.ErrEmailNotFound) {
			return nil, false, errx.New(errx.NotFound, "message not found")
		}
		errs.CaptureException(err)
		return nil, false, errx.InternalError()
	}

	out := &models.ForwardedMessage{
		ID:        msg.ID,
		Folder:    models.NormalizeFolder(msg.Folder, msg.Flags),
		EmailID:   msg.EmailID,
		ThreadID:  msg.ThreadID,
		InReplyTo: msg.InReplyTo,
		From:      msg.FromAddr,
		To:        msg.ToAddr,
		CC:        msg.CC,
		BCC:       msg.BCC,
		Subject:   msg.Subject,
		Date:      msg.SentDate,
	}
	if out.Date.IsZero() {
		out.Date = msg.InternalDate
	}

	// A missing body forwards the preview; the composer warns before sending.
	var truncated bool
	out.BodyPlain, out.BodyHTML, truncated = s.storedBody(ctx, orgID, ownerID, msg.EmailID, id, msg.Snippet, isFixtureMessage(msg.MessageID))
	return out, truncated, nil
}

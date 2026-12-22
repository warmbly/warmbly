package tasks

import (
	"context"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// GetCampaignSequences returns the sequences for a campaign ordered by position
func (s *tasksService) GetCampaignSequences(ctx context.Context, campaignID uuid.UUID) ([]models.Sequence, error) {
	return s.campaignRepo.GetSequencesByCampaignID(ctx, campaignID)
}

// testContact stands in when no real contact is chosen for a test send.
func testContact(recipient string) models.Contact {
	return models.Contact{
		ID:        uuid.New(),
		FirstName: "Test",
		LastName:  "Recipient",
		Email:     recipient,
		Company:   "Test Company",
	}
}

// SendTestEmail renders a campaign step as the send path would and mails it to
// recipient through one of the organization's mailboxes. contact, when given,
// is the real contact the copy is rendered for; nil uses a placeholder. The
// message carries the campaign's attachments, the mailbox signature and the
// opt-out footer, so what lands in the tester's inbox is what a lead gets.
// expectedAttachments, when non-nil, must equal the step's current file ids or nothing is sent.
func (s *tasksService) SendTestEmail(ctx context.Context, orgID uuid.UUID, accountID uuid.UUID, recipient string, campaign *models.Campaign, sequence *models.Sequence, contact *models.Contact, expectedAttachments *[]uuid.UUID) *errx.Error {
	// Any member allowed to send may test from any of the organization's
	// mailboxes, not only the ones they connected. GetByID is the full row
	// (the org-scoped Get omits worker_id, which the send needs).
	account, err := s.emailRepo.GetByID(ctx, accountID)
	if err != nil || account == nil || account.OrganizationID == nil || *account.OrganizationID != orgID {
		return errx.New(errx.NotFound, "email account not found")
	}

	attachments, xerr := s.testAttachmentRefs(ctx, campaign.ID, sequence.ID, expectedAttachments)
	if xerr != nil {
		return xerr
	}

	renderFor := testContact(recipient)
	if contact != nil {
		renderFor = *contact
	}

	// A test send carries the real opt-out footer and header so the sender
	// sees exactly what a recipient will, but its link names no contact
	// (uuid.Nil), so clicking it can never suppress anyone.
	optOut := s.resolveOptOut(ctx, orgID, campaign)
	var unsubscribeURL string
	if s.unsubLinks != nil && s.unsubLinks.Enabled() {
		unsubscribeURL = s.mintUnsubscribeLink(ctx, resolveOptOutOrigin(account, campaign), orgID, campaign.ID, uuid.Nil)
	}

	extra := templateContext(account, unsubscribeURL)
	extra.campaignID, extra.stepID = campaign.ID, sequence.ID
	rendered := previewTemplatesWith(sequence.Subject, sequence.BodyHTML, sequence.BodyPlain, renderFor, extra)
	if len(rendered.Errors) > 0 {
		return errx.New(errx.BadRequest, rendered.Errors[0])
	}
	bodyHTML, bodyPlain := finishBody(rendered.BodyHTML, rendered.BodyPlain, campaign.TextOnly, account, &optOut, unsubscribeURL)
	subject := "[TEST] " + rendered.Subject

	headerURL := ""
	if campaign.UnsubscribeHeader {
		headerURL = unsubscribeURL
	}

	// Tracking is deliberately off: a test open or click must not count.
	emailMsg := EmailMessage{
		From:           account.Email,
		To:             []string{recipient},
		Subject:        subject,
		BodyHTML:       bodyHTML,
		BodyPlain:      bodyPlain,
		MessageID:      generateMessageID(account.SendFrom()),
		IsWarmup:       false,
		UnsubscribeURL: headerURL,
		Attachments:    attachments,
	}

	taskID := uuid.New()
	if s.taskRepo == nil {
		return errx.InternalError()
	}
	if err := s.taskRepo.CreateTask(ctx, &repository.Task{ID: taskID, TaskType: "email", EmailAccountID: account.ID, Status: "active", MessageID: emailMsg.MessageID, CreatedAt: time.Now(), UpdatedAt: time.Now()}); err != nil {
		return errx.InternalError()
	}
	if err := s.emailSender.Send(ctx, taskID, emailMsg, *account); err != nil {
		_ = s.taskRepo.RecordTaskFailure(ctx, taskID, "Test send not dispatched", "Outbound admission or publication failed")
		return errx.New(errx.Internal, fmt.Sprintf("failed to send test email: %v", err))
	}

	return nil
}

// ErrTestAttachmentsChanged refuses a test whose reviewed file list no longer matches the step's.
var ErrTestAttachmentsChanged = errx.NewWithIdentifier(errx.Conflict, "test_attachments_changed",
	"The files this step attaches changed since you reviewed the test. Nothing was sent. Review the test again.")

// testAttachmentRefs reads the step's files once, checking them against expected when it is non-nil.
func (s *tasksService) testAttachmentRefs(ctx context.Context, campaignID, sequenceID uuid.UUID, expected *[]uuid.UUID) ([]models.AttachmentRef, *errx.Error) {
	if expected == nil {
		return s.campaignAttachmentRefs(ctx, campaignID, sequenceID), nil
	}
	unavailable := errx.New(errx.ServiceUnavailable, "The step's attachments couldn't be checked, so nothing was sent. Try again.")
	if s.attachmentRepo == nil {
		return nil, unavailable
	}
	atts, err := s.attachmentRepo.ListForStep(ctx, campaignID, sequenceID)
	if err != nil {
		log.Warn().Err(err).Str("campaign_id", campaignID.String()).Msg("Failed to load campaign attachments for a checked test send")
		return nil, unavailable
	}
	want := make(map[uuid.UUID]struct{}, len(*expected))
	for _, id := range *expected {
		want[id] = struct{}{}
	}
	if len(want) != len(*expected) || len(atts) != len(want) {
		return nil, ErrTestAttachmentsChanged
	}
	refs := make([]models.AttachmentRef, 0, len(atts))
	for _, a := range atts {
		if _, ok := want[a.ID]; !ok {
			return nil, ErrTestAttachmentsChanged
		}
		refs = append(refs, models.AttachmentRef{S3Key: a.S3Key, Filename: a.Filename, MimeType: a.MimeType})
	}
	return refs, nil
}

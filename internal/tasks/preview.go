package tasks

import (
	"context"
	"strings"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/app/unsublink"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhtml"
)

// EmailPreviewInput is one step's templates plus the context the send path
// would have: the contact to render for, the campaign (opt-out footer,
// attachments, plain-text rule) and the sending mailbox (signature, From).
// Campaign and Account are optional; without them the preview is templates only.
type EmailPreviewInput struct {
	Subject   string
	BodyHTML  string
	BodyPlain string
	Contact   models.Contact
	Campaign  *models.Campaign
	Account   *models.Email
	// SequenceID names the step being previewed, so the attachment list is the
	// one that step sends. Zero lists the campaign-wide files only.
	SequenceID uuid.UUID
	SavedCopy  bool
}

// EmailPreviewFrom is the sender as the recipient will see it.
type EmailPreviewFrom struct {
	Name  string `json:"name"`
	Email string `json:"email"`
}

// EmailPreviewAttachment is an attachment the send would carry, metadata only.
type EmailPreviewAttachment struct {
	ID       uuid.UUID `json:"id"`
	Filename string    `json:"filename"`
	Size     int64     `json:"size"`
	MimeType string    `json:"mime_type"`
}

// EmailPreview is the rendered message with everything the send path adds
// after the template: signature, opt-out footer, sender and attachments.
type EmailPreview struct {
	TemplatePreview
	From        *EmailPreviewFrom        `json:"from,omitempty"`
	Attachments []EmailPreviewAttachment `json:"attachments,omitempty"`
	// AIBlocks lists the copy's AI blocks and whether this contact's is written.
	AIBlocks []models.LeadEmailAIBlock `json:"ai_blocks,omitempty"`
	// Lead reports the contact is a lead of the campaign, so its AI copy can be written ahead.
	Lead bool `json:"lead,omitempty"`
	// Personalized reports the lead has their own copy of this step, which they get instead.
	Personalized bool       `json:"personalized,omitempty"`
	SavedCopy    bool       `json:"saved_copy,omitempty"`
	VariantID    *uuid.UUID `json:"variant_id,omitempty"`
	Missing      []string   `json:"missing,omitempty"`
}

// PreviewEmail renders a step the way the send path assembles it for one
// contact: template and spintax, then the plain-text rule, the mailbox
// signature and the opt-out footer, in send order. Tracking is left out since
// it only rewrites URLs. The opt-out link names no contact, so it can never
// suppress anyone if clicked.
func (s *tasksService) PreviewEmail(ctx context.Context, orgID uuid.UUID, in EmailPreviewInput) *EmailPreview {
	unsubURL := PreviewUnsubscribeLink
	var optOut *models.UnsubscribeSettings
	textOnly := false
	if in.Campaign != nil {
		// An inert example on the real origin rather than a minted link: a
		// preview is a read path, rendered on every keystroke, and has no
		// business writing a ticket per render.
		if s.unsubLinks != nil && s.unsubLinks.Enabled() {
			unsubURL = s.unsubLinks.TicketURL(resolveOptOutOrigin(in.Account, in.Campaign), unsublink.ExampleTicket)
		}
		settings := s.resolveOptOut(ctx, orgID, in.Campaign)
		optOut = &settings
		textOnly = in.Campaign.TextOnly
	}

	var variantID *uuid.UUID
	var sentSubject string
	if in.SavedCopy {
		step, ok := s.savedPreviewStep(ctx, orgID, in)
		if !ok {
			return &EmailPreview{TemplatePreview: TemplatePreview{Errors: []string{"Unable to read this contact's saved email step."}}}
		}
		in.Subject, in.BodyHTML, in.BodyPlain = step.subject, step.bodyHTML, step.bodyPlain
		variantID, sentSubject = step.variantID, step.sentSubject
	}
	context := templateContext(in.Account, unsubURL)
	if in.Campaign != nil {
		context.campaignID = in.Campaign.ID
	}
	context.stepID = in.SequenceID
	out := &EmailPreview{TemplatePreview: previewTemplatesWith(in.Subject, in.BodyHTML, in.BodyPlain, in.Contact, context)}
	out.SavedCopy, out.VariantID = in.SavedCopy, variantID
	if in.SavedCopy {
		out.Missing = missingFor(map[string]string{"FirstName": in.Contact.FirstName, "LastName": in.Contact.LastName, "Company": in.Contact.Company, "Phone": in.Contact.Phone, "Email": in.Contact.Email}, in.Subject, in.BodyHTML, in.BodyPlain)
	}
	resolved := s.previewLead(ctx, out, in)
	blocks := s.AIBlockIDs(in.BodyHTML)
	for _, b := range blocks {
		_, ok := resolved[b.ID]
		out.AIBlocks = append(out.AIBlocks, models.LeadEmailAIBlock{ID: b.ID, Name: b.Name, Written: ok})
	}
	out.Subject, out.BodyHTML, out.BodyPlain = previewAIVariables(out.Subject, out.BodyHTML, out.BodyPlain, resolved, blocks)
	if sentSubject != "" {
		out.Subject = sentSubject
	}
	out.BodyHTML, out.BodyPlain = finishBody(out.BodyHTML, out.BodyPlain, textOnly, in.Account, optOut, unsubURL)
	// Linted on what the author wrote, sized on what ships: the findings have
	// to name the markup they can go and fix, but Gmail measures the wire. A
	// plain-text campaign sends no HTML part at all, so there is no client
	// left to be incompatible with and the notes would only be noise.
	if !textOnly {
		out.HTMLFindings = mailhtml.Lint(in.BodyHTML, len(out.BodyHTML))
	}

	if in.Account != nil {
		out.From = &EmailPreviewFrom{Name: context.Sender.Name, Email: context.Sender.Email}
	}
	if in.Campaign != nil && s.attachmentRepo != nil {
		atts, err := s.attachmentRepo.ListForStep(ctx, in.Campaign.ID, in.SequenceID)
		if err != nil {
			log.Warn().Err(err).Str("campaign_id", in.Campaign.ID.String()).Msg("preview: load campaign attachments failed")
		}
		for _, a := range atts {
			out.Attachments = append(out.Attachments, EmailPreviewAttachment{ID: a.ID, Filename: a.Filename, Size: a.Size, MimeType: a.MimeType})
		}
	}
	return out
}

type savedPreview struct {
	leadStepSource
	sentSubject string
}

func (s *tasksService) savedPreviewStep(ctx context.Context, orgID uuid.UUID, in EmailPreviewInput) (savedPreview, bool) {
	if in.Campaign == nil || in.SequenceID == uuid.Nil || in.Contact.ID == uuid.Nil {
		return savedPreview{}, false
	}
	steps, err := s.campaignRepo.GetSequencesByCampaignID(ctx, in.Campaign.ID)
	if err != nil {
		return savedPreview{}, false
	}
	for i, step := range steps {
		if step.ID != in.SequenceID || !isEmailStep(&step) {
			continue
		}
		src, err := s.leadStepCopy(ctx, orgID, in.Campaign.ID, in.Contact.ID, &step, true)
		if err != nil {
			return savedPreview{}, false
		}
		out := savedPreview{leadStepSource: src}
		if step.ThreadReply {
			parent := s.threadParent(ctx, in.Campaign.ID, in.Contact.ID, &step)
			switch {
			case parent != nil && parent.SubjectSent && parent.Subject != "":
				out.sentSubject, out.subject = parent.Subject, ""
			case parent != nil && parent.Subject != "":
				out.subject = parent.Subject
			case strings.TrimSpace(step.Subject) == "":
				if inherited := models.StepSubject(steps, i); inherited != step.Subject {
					out.subject = inherited
				}
			}
		}
		return out, true
	}
	return savedPreview{}, false
}

// previewLead reads what a real lead of the campaign has for the step: whether
// they have their own copy, and the AI copy already written for them.
func (s *tasksService) previewLead(ctx context.Context, out *EmailPreview, in EmailPreviewInput) map[string]string {
	if in.Campaign == nil || in.Contact.ID == uuid.Nil || in.SequenceID == uuid.Nil || s.leadReview == nil {
		return nil
	}
	if _, err := s.leadReview.GetLead(ctx, in.Campaign.ID, in.Contact.ID); err != nil {
		return nil
	}
	out.Lead = true
	if o, err := s.leadOverride(ctx, in.Campaign.ID, in.Contact.ID, in.SequenceID); err == nil && o != nil {
		out.Personalized = true
	}
	resolved, err := s.campaignProgressRepo.GetResolvedAIVariables(ctx, in.Campaign.ID, in.Contact.ID, in.SequenceID)
	if err != nil {
		log.Warn().Err(err).Str("campaign_id", in.Campaign.ID.String()).Msg("preview: read written AI copy failed")
		return nil
	}
	return resolved
}

// dropBlankHTMLPart removes an HTML alternative that would render nothing.
//
// An empty HTML part is worse than no HTML part: every modern client prefers
// text/html, so the recipient reads a blank message while the real copy sits
// unread in the text alternative. It catches whatever produced the row, which
// is the composer's <div></div> placeholder on an API-created step, but also a
// variant whose HTML-only spintax resolved away.
//
// With no plain part either there is nothing to fall back to, so the body is
// left alone; a campaign in that state is refused at start instead.
func dropBlankHTMLPart(bodyHTML, bodyPlain string) string {
	if bodyHTML == "" || strings.TrimSpace(bodyPlain) == "" {
		return bodyHTML
	}
	if mailhtml.HasContent(bodyHTML) {
		return bodyHTML
	}
	return ""
}

// finishBody applies what the send path adds after rendering, in its order:
// derive the plain part, drop HTML for a plain-text campaign, turn a
// hand-placed unsubscribe link into an anchor, add the mailbox signature,
// then the opt-out footer (nil settings skip it). Shared by the preview and
// the test send so both show what a recipient gets.
func finishBody(bodyHTML, bodyPlain string, textOnly bool, account *models.Email, optOut *models.UnsubscribeSettings, unsubURL string) (string, string) {
	if bodyPlain == "" && bodyHTML != "" {
		bodyPlain = ExtractPlainTextFromHTML(bodyHTML)
	}
	if textOnly {
		bodyHTML = ""
	}
	// Shared with the send path, so the preview and the test send show the
	// same message a recipient gets.
	bodyHTML = dropBlankHTMLPart(bodyHTML, bodyPlain)
	// After the plain part is derived, so plain text keeps the URL it needs.
	linkText := ""
	if optOut != nil {
		linkText = optOut.LinkText
	}
	bodyHTML = linkifyUnsubscribeURL(bodyHTML, unsubURL, linkText)
	if account != nil && account.SignatureSync {
		if bodyHTML != "" {
			bodyHTML = AddSignature(bodyHTML, account.SignatureHTML, true)
		}
		if bodyPlain != "" {
			bodyPlain = AddSignature(bodyPlain, account.SignaturePlain, false)
		}
	}
	if optOut != nil {
		bodyHTML, bodyPlain = appendOptOut(bodyHTML, bodyPlain, *optOut, unsubURL)
	}
	// Last, as in the send path, so the preview shows the markup that ships
	// rather than the markup that was written.
	bodyHTML = mailhtml.InlineCSS(bodyHTML)
	return bodyHTML, bodyPlain
}

// campaignAttachmentRefs lists the files one step's send carries, as the refs
// the worker resolves from object storage: the campaign-wide files plus the
// ones scoped to that step (uuid.Nil = campaign-wide only). A load failure
// sends without them rather than failing the send, and is logged.
func (s *tasksService) campaignAttachmentRefs(ctx context.Context, campaignID, sequenceID uuid.UUID) []models.AttachmentRef {
	if s.attachmentRepo == nil {
		return nil
	}
	atts, err := s.attachmentRepo.ListForStep(ctx, campaignID, sequenceID)
	if err != nil {
		log.Warn().Err(err).Str("campaign_id", campaignID.String()).Msg("Failed to load campaign attachments")
		return nil
	}
	refs := make([]models.AttachmentRef, 0, len(atts))
	for _, a := range atts {
		refs = append(refs, models.AttachmentRef{S3Key: a.S3Key, Filename: a.Filename, MimeType: a.MimeType})
	}
	return refs
}

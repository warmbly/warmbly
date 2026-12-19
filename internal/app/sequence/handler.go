package sequence

import (
	"context"
	"fmt"
	"strings"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/observability/errs"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhtml"
	"github.com/warmbly/warmbly/internal/pkg/tmplvars"
)

func (s *sequenceService) Create(ctx context.Context, orgID, campaignID string) (*models.Sequence, *errx.Error) {
	return s.sequenceRepository.Create(ctx, orgID, campaignID, nil, nil)
}

func (s *sequenceService) Append(ctx context.Context, orgID, campaignID string, data *models.UpdateSequence) (*models.Sequence, *errx.Error) {
	if err := checkCopy(data); err != nil {
		return nil, errx.InvalidTemplate(err)
	}
	if data != nil && data.BodyHTML == nil && data.BodyPlain != nil && strings.TrimSpace(*data.BodyPlain) != "" {
		html := mailhtml.FromText(*data.BodyPlain)
		data.BodyHTML = &html
	}
	return s.sequenceRepository.Create(ctx, orgID, campaignID, data, func(steps []models.Sequence) bool {
		_, ok := linearChain(steps, true)
		return ok
	})
}

func (s *sequenceService) Get(ctx context.Context, orgID, campaignID string) ([]models.Sequence, *errx.Error) {
	return s.sequenceRepository.Get(ctx, orgID, campaignID)
}

func (s *sequenceService) Update(ctx context.Context, orgID, campaignID, sequenceID string, data *models.UpdateSequence) (*models.Sequence, *errx.Error) {
	if err := checkCopy(data); err != nil {
		return nil, errx.InvalidTemplate(err)
	}
	s.deriveBodyHTML(ctx, orgID, campaignID, sequenceID, data)
	// Branch routing is resolved (and made safe against deleted/dangling targets
	// and loops) at schedule time in the repository's finder; the repository also
	// validates branch shape before persisting. No cross-step write validation is
	// needed here — the canvas only ever points a branch at a real step or stop.
	return s.sequenceRepository.Update(ctx, orgID, campaignID, sequenceID, data)
}

// checkCopy refuses any copy field in the write that would not render as written.
func checkCopy(data *models.UpdateSequence) error {
	if data == nil {
		return nil
	}
	var parts []tmplvars.Part
	for _, f := range []struct {
		name string
		val  *string
	}{{"subject", data.Subject}, {"body", data.BodyHTML}, {"plain-text body", data.BodyPlain}} {
		if f.val != nil {
			parts = append(parts, tmplvars.Part{Name: f.name, Text: *f.val, HTML: f.val == data.BodyHTML})
		}
	}
	if err := tmplvars.CheckCopy(parts...); err != nil {
		return err
	}
	tmplvars.CanonicalizeAll(data.Subject, data.BodyHTML, data.BodyPlain)
	return nil
}

// deriveBodyHTML fills in the HTML part for a plain-only write.
//
// The API and the agent tools set body_plain and nothing else, while the send
// path puts body_html on the wire as the text/html alternative that every
// modern client prefers. A step left on the composer's empty placeholder
// therefore arrived blank, with the real copy only in the text fallback.
//
// Only when the stored HTML has nothing in it: an author who wrote both parts
// keeps the HTML they designed, and a caller that sends body_html explicitly
// is never second-guessed.
func (s *sequenceService) deriveBodyHTML(ctx context.Context, orgID, campaignID, sequenceID string, data *models.UpdateSequence) {
	if data == nil || data.BodyPlain == nil || data.BodyHTML != nil {
		return
	}
	if strings.TrimSpace(*data.BodyPlain) == "" {
		return
	}
	steps, xerr := s.sequenceRepository.Get(ctx, orgID, campaignID)
	if xerr != nil {
		return
	}
	for _, step := range steps {
		if step.ID.String() != sequenceID {
			continue
		}
		if mailhtml.HasContent(step.BodyHTML) {
			return
		}
		derived := mailhtml.FromText(*data.BodyPlain)
		data.BodyHTML = &derived
		return
	}
}

// UpdateLayout persists only step canvas coordinates (drag-to-stick). Cosmetic
// and high-churn, so it stays out of the audited content-update path.
func (s *sequenceService) UpdateLayout(ctx context.Context, orgID, campaignID string, positions []models.SequencePosition) *errx.Error {
	return s.sequenceRepository.UpdateLayout(ctx, orgID, campaignID, positions)
}

// Delete removes a step. Its attachment rows go with it through the cascade,
// so the objects behind them are listed first and dropped once the delete has
// committed — otherwise the bytes stay in storage against the org's quota with
// no row left to reach them.
func (s *sequenceService) Delete(ctx context.Context, orgID, campaignID, sequenceID string) *errx.Error {
	keys := s.stepObjectKeys(ctx, campaignID, sequenceID)

	if xerr := s.sequenceRepository.Delete(ctx, orgID, campaignID, sequenceID); xerr != nil {
		return xerr
	}

	for _, key := range keys {
		if err := s.storage.Delete(ctx, key); err != nil {
			errs.CaptureException(fmt.Errorf("sequence %s delete: object %s: %w", sequenceID, key, err))
		}
	}
	return nil
}

// stepObjectKeys lists the storage keys of the files scoped to one step. Best
// effort: a step still deletes when they cannot be read, it just leaves its
// objects behind rather than refusing the edit.
func (s *sequenceService) stepObjectKeys(ctx context.Context, campaignID, sequenceID string) []string {
	if s.attachmentRepo == nil || s.storage == nil {
		return nil
	}
	cID, err := uuid.Parse(campaignID)
	if err != nil {
		return nil
	}
	sID, err := uuid.Parse(sequenceID)
	if err != nil {
		return nil
	}
	atts, err := s.attachmentRepo.ListForStep(ctx, cID, sID)
	if err != nil {
		errs.CaptureException(fmt.Errorf("sequence %s delete: list attachments: %w", sequenceID, err))
		return nil
	}
	keys := make([]string, 0, len(atts))
	for _, a := range atts {
		// ListForStep also returns the campaign-wide files, which outlive the step.
		if a.SequenceID != nil && *a.SequenceID == sID {
			keys = append(keys, a.S3Key)
		}
	}
	return keys
}

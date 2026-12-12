package emailsend

import (
	"context"
	"fmt"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/attachmenttype"
)

// MaxAttachmentTotalBytes bounds the files one unibox send carries together. It
// matches the per-file cap, which already leaves room under the ~25 MB provider
// ceilings once base64 is counted, so a reply never grows past a single file.
const MaxAttachmentTotalBytes int64 = attachmenttype.MaxBytes

// ErrAttachmentsUnavailable refuses files on a server that does not accept
// them yet (UNIBOX_ATTACHMENTS is off), before anything is stored or queued.
func ErrAttachmentsUnavailable() *errx.Error {
	return errx.NewWithIdentifier(errx.ServiceUnavailable, "attachments_unavailable",
		"attachments on unibox replies are not enabled on this server")
}

// ResolveAttachments checks that ids name at most MaxUniboxAttachments distinct
// files of the organization, totalling at most MaxAttachmentTotalBytes, and
// returns them in the order named. Any id the organization does not own is
// refused as not found, so a foreign id reveals nothing.
func ResolveAttachments(ctx context.Context, lookup AttachmentLookup, orgID uuid.UUID, ids []uuid.UUID) ([]models.UniboxAttachment, *errx.Error) {
	if len(ids) == 0 {
		return []models.UniboxAttachment{}, nil
	}
	seen := make(map[uuid.UUID]bool, len(ids))
	unique := make([]uuid.UUID, 0, len(ids))
	for _, id := range ids {
		// The zero id names no file; refusing it, like any unknown id, keeps a
		// reply from going out without the file the caller meant.
		if id == uuid.Nil {
			return nil, errx.NewWithIdentifier(errx.NotFound, "attachment_not_found", "attachment not found")
		}
		if seen[id] {
			continue
		}
		seen[id] = true
		unique = append(unique, id)
	}
	if len(unique) > models.MaxUniboxAttachments {
		return nil, errx.NewWithIdentifier(errx.BadRequest, "too_many_attachments",
			fmt.Sprintf("a reply can carry at most %d attachments", models.MaxUniboxAttachments))
	}
	if lookup == nil {
		return nil, ErrAttachmentsUnavailable()
	}
	atts, err := lookup.ListByIDs(ctx, orgID, unique)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	if len(atts) != len(unique) {
		return nil, errx.NewWithIdentifier(errx.NotFound, "attachment_not_found", "attachment not found")
	}
	var total int64
	for _, a := range atts {
		total += a.Size
	}
	if total > MaxAttachmentTotalBytes {
		return nil, errx.NewWithIdentifier(errx.BadRequest, "attachments_too_large",
			fmt.Sprintf("attachments on one reply must total at most %d MB", MaxAttachmentTotalBytes>>20))
	}
	return atts, nil
}

// checkAttachments resolves the files a send names and returns their ids.
func (s *emailSendService) checkAttachments(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) ([]uuid.UUID, *errx.Error) {
	atts, xerr := ResolveAttachments(ctx, s.attachments, orgID, ids)
	if xerr != nil {
		return nil, xerr
	}
	out := make([]uuid.UUID, 0, len(atts))
	for _, a := range atts {
		out = append(out, a.ID)
	}
	return out, nil
}

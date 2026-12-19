// Unibox attachment upload. A file uploaded here is named by id on a unibox
// reply (POST /unibox/reply) or an agent draft (PUT /unibox/ai-drafts/by-thread),
// and the worker fetches it from private object storage when the send goes out.
// It shares the campaign attachment format allowlist, per-file cap and the
// organization's storage quota.

package handler

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/app/emailsend"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/storage"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/attachmenttype"
)

// uniboxAttachmentLookup is the store new files are checked against, or nil
// while this server does not accept them (UNIBOX_ATTACHMENTS off).
func (h *Handler) uniboxAttachmentLookup() emailsend.AttachmentLookup {
	if !h.UniboxAttachmentsEnabled || h.UniboxAttachmentRepo == nil {
		return nil
	}
	return h.UniboxAttachmentRepo
}

// UploadUniboxAttachment — POST /unibox/attachments (multipart "file")
func (h *Handler) UploadUniboxAttachment(c *gin.Context) {
	orgID := middleware.GetOrganizationID(c)
	if orgID == nil {
		errx.JSON(c, errx.New(errx.BadRequest, "no organization selected"))
		return
	}
	if !h.gateUnibox(c) {
		return
	}
	if h.Storage == nil {
		errx.JSON(c, errx.New(errx.ServiceUnavailable, "object storage not configured"))
		return
	}
	if h.uniboxAttachmentLookup() == nil || h.AttachmentRepo == nil || h.FeatureGateService == nil {
		errx.JSON(c, emailsend.ErrAttachmentsUnavailable())
		return
	}
	// API keys carry no user; the file then belongs to the workspace alone.
	var userID *uuid.UUID
	if id, err := middleware.GetUserUUID(c); err == nil && id != uuid.Nil {
		userID = &id
	}

	// Cap the body before the first form field is read: that read parses the
	// whole multipart payload.
	c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, attachmentMaxBytes+(1<<20))

	fh, err := c.FormFile("file")
	if err != nil {
		errx.JSON(c, errx.New(errx.BadRequest, "file is required"))
		return
	}
	if fh.Size <= 0 || fh.Size > attachmentMaxBytes {
		errx.JSON(c, errx.New(errx.BadRequest, fmt.Sprintf("file must be between 1 byte and %d MB", mb(attachmentMaxBytes))))
		return
	}
	filename := sanitizeFilename(fh.Filename)
	src, err := fh.Open()
	if err != nil {
		errx.JSON(c, errx.InternalError())
		return
	}
	defer src.Close()
	body, err := io.ReadAll(io.LimitReader(src, attachmentMaxBytes+1))
	if err != nil {
		errx.JSON(c, errx.InternalError())
		return
	}
	validated, err := attachmenttype.Validate(filename, body)
	if err != nil {
		errx.JSON(c, errx.NewWithIdentifier(errx.BadRequest, "invalid_attachment", "Use a supported attachment with matching content and filename: PDF, DOCX, XLSX, PPTX, CSV, TSV, TXT, PNG, JPEG, GIF, WebP or ZIP."))
		return
	}
	size := int64(len(body))

	// A fast refusal before the bytes are copied; CreateWithinQuota is the check that counts.
	limit, xerr := h.FeatureGateService.GetStorageLimitBytes(c.Request.Context(), *orgID)
	if xerr != nil {
		errx.JSON(c, xerr)
		return
	}
	used, err := h.AttachmentRepo.SumStorageUsedByOrg(c.Request.Context(), *orgID)
	if err != nil {
		errx.JSON(c, errx.InternalError())
		return
	}
	if used+size > limit {
		errx.JSON(c, errx.StorageLimitReached(used, limit, size))
		return
	}

	key := models.UniboxAttachmentObjectKey(*orgID)
	if err := h.Storage.Put(c.Request.Context(), key, bytes.NewReader(body), storage.DownloadType(validated.MIME)); err != nil {
		errx.JSON(c, errx.InternalError())
		return
	}

	att := &models.UniboxAttachment{
		OrganizationID: *orgID,
		UserID:         userID,
		Filename:       filename,
		Size:           size,
		MimeType:       validated.MIME,
		S3Key:          key,
	}
	limitFn := func(ctx context.Context) (int64, error) {
		l, xerr := h.FeatureGateService.GetStorageLimitBytes(ctx, *orgID)
		if xerr != nil {
			return 0, xerr
		}
		return l, nil
	}
	created, used, limit, err := h.UniboxAttachmentRepo.CreateWithinQuota(c.Request.Context(), att, limitFn)
	if err != nil {
		h.deleteObjectDetached(c.Request.Context(), key)
		errx.JSON(c, errx.InternalError())
		return
	}
	if !created {
		h.deleteObjectDetached(c.Request.Context(), key)
		errx.JSON(c, errx.StorageLimitReached(used, limit, size))
		return
	}

	h.auditOrg(c, models.AuditActionCreate, models.AuditEntityUnibox, &att.ID, nil, map[string]string{
		"scope": "attachment", "filename": filename,
	})
	c.JSON(http.StatusCreated, att)
}

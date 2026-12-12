package repository

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
)

// UniboxAttachmentRepository stores the files an organization uploads for unibox
// replies and agent drafts. Every read is scoped by organization_id.
type UniboxAttachmentRepository interface {
	// CreateWithinQuota inserts the row only if the organization's stored total
	// stays within the limit, under the same lock as every other quota writer.
	CreateWithinQuota(ctx context.Context, att *models.UniboxAttachment, limitFn StorageLimitFunc) (created bool, used, limit int64, err error)
	// ListByIDs returns the organization's files among ids, in the order named.
	// Ids that are not the organization's, or whose object key is outside its
	// unibox-attachments/<org>/ prefix, are absent from the result.
	ListByIDs(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) ([]models.UniboxAttachment, error)
}

type uniboxAttachmentRepository struct {
	DB *db.DB
}

func NewUniboxAttachmentRepository(database *db.DB) UniboxAttachmentRepository {
	return &uniboxAttachmentRepository{DB: database}
}

const uniboxAttachmentCols = `id, organization_id, user_id, filename, size, mime_type, s3_key, created_at`

func scanUniboxAttachment(row pgx.Row, a *models.UniboxAttachment) error {
	return row.Scan(&a.ID, &a.OrganizationID, &a.UserID, &a.Filename, &a.Size, &a.MimeType, &a.S3Key, &a.CreatedAt)
}

func (r *uniboxAttachmentRepository) CreateWithinQuota(ctx context.Context, att *models.UniboxAttachment, limitFn StorageLimitFunc) (bool, int64, int64, error) {
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		return false, 0, 0, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if err := LockStorageQuota(ctx, tx, att.OrganizationID); err != nil {
		return false, 0, 0, err
	}
	limit, err := limitFn(ctx)
	if err != nil {
		return false, 0, 0, err
	}
	used, err := storageUsedTx(ctx, tx, att.OrganizationID)
	if err != nil {
		return false, 0, limit, err
	}
	if used+att.Size > limit {
		return false, used, limit, nil
	}
	if err := scanUniboxAttachment(tx.QueryRow(ctx, `
		INSERT INTO unibox_attachments (organization_id, user_id, filename, size, mime_type, s3_key)
		VALUES ($1, $2, $3, $4, $5, $6)
		RETURNING `+uniboxAttachmentCols,
		att.OrganizationID, att.UserID, att.Filename, att.Size, att.MimeType, att.S3Key,
	), att); err != nil {
		return false, used, limit, err
	}
	return true, used + att.Size, limit, tx.Commit(ctx)
}

func (r *uniboxAttachmentRepository) ListByIDs(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) ([]models.UniboxAttachment, error) {
	out := make([]models.UniboxAttachment, 0, len(ids))
	if len(ids) == 0 {
		return out, nil
	}
	rows, err := r.DB.Query(ctx, `SELECT `+uniboxAttachmentCols+`
		FROM unibox_attachments
		WHERE organization_id = $1 AND id = ANY($2::uuid[])`, orgID, ids)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	byID := make(map[uuid.UUID]models.UniboxAttachment, len(ids))
	for rows.Next() {
		var a models.UniboxAttachment
		if err := scanUniboxAttachment(rows, &a); err != nil {
			return nil, err
		}
		// A row whose key leaves the organization's own prefix (an imported row
		// can carry any key) is treated as absent, so its object is never sent.
		if !a.OwnedBy(orgID) {
			continue
		}
		byID[a.ID] = a
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for _, id := range ids {
		if a, ok := byID[id]; ok {
			out = append(out, a)
		}
	}
	return out, nil
}

package repository

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/utils/paging"
)

// Enqueue once per stored message, even without automatic tagging or a campaign.
func (r *uniboxRepository) QueueSenderVerification(ctx context.Context, accountID, id uuid.UUID) error {
	_, err := r.db.Exec(ctx, `
		INSERT INTO unibox_sender_verifications (unibox_email_id)
		SELECT id FROM unibox_emails WHERE id = $1 AND email_id = $2
		    AND folder NOT IN ('sent', 'drafts') AND provider_folder NOT IN ('sent', 'drafts')
		ON CONFLICT DO NOTHING`, id, accountID)
	return err
}

// Link only the claimed reply and the lead it answers. A replay cannot reopen a resolved notice.
func (r *campaignProgressRepository) HoldForVerification(ctx context.Context, orgID, id, claim, campaignID, contactID uuid.UUID) error {
	_, err := resultDB(ctx, r.db).Exec(ctx, `
		INSERT INTO unibox_sender_verifications (unibox_email_id, campaign_id, contact_id)
		SELECT u.id, cl.campaign_id, cl.contact_id
		FROM unibox_emails u
		JOIN email_accounts ea ON ea.id = u.email_id
		JOIN campaigns c ON c.organization_id = ea.organization_id
		JOIN campaign_leads cl ON cl.campaign_id = c.id
		WHERE ea.organization_id = $1 AND u.id = $2 AND u.campaign_reply_claim_token = $3
		    AND u.campaign_reply_processed_at IS NULL AND cl.campaign_id = $4 AND cl.contact_id = $5
		    AND u.folder NOT IN ('sent', 'drafts') AND u.provider_folder NOT IN ('sent', 'drafts')
		FOR UPDATE OF cl
		ON CONFLICT (unibox_email_id) DO UPDATE
		  SET campaign_id = EXCLUDED.campaign_id, contact_id = EXCLUDED.contact_id
		  WHERE unibox_sender_verifications.resolved_at IS NULL
		      AND unibox_sender_verifications.campaign_id IS NULL`, orgID, id, claim, campaignID, contactID)
	return err
}

func (r *uniboxRepository) PendingVerifications(ctx context.Context, orgID uuid.UUID, allowed []uuid.UUID, after time.Time, afterID uuid.UUID, limit int) (*models.MailSearchResult, error) {
	q := `SELECT u.` + strings.Join(mailFieldsPreview, ", u.") + `
		FROM unibox_sender_verifications v
		JOIN unibox_emails u ON u.id = v.unibox_email_id
		WHERE v.resolved_at IS NULL
		  AND u.email_id IN (SELECT id FROM email_accounts WHERE organization_id = $1)
		  AND ($2::uuid[] IS NULL OR u.email_id = ANY($2))
		  AND ($3::uuid IS NULL OR (u.internal_date, u.id) > ($4, $3))
		ORDER BY u.internal_date, u.id LIMIT $5`
	var cursor *uuid.UUID
	if afterID != uuid.Nil {
		cursor = &afterID
	}
	result, err := r.queryPreviewList(ctx, q, []any{orgID, allowed, cursor, after, limit + 1}, limit)
	if err != nil {
		return nil, err
	}
	if result.Pagination.HasMore {
		last := result.Data[len(result.Data)-1]
		result.Pagination.NextCursor = paging.EncodeTime(last.InternalDate, last.ID)
	}
	return result, nil
}

func (r *uniboxRepository) ResolveVerification(ctx context.Context, orgID, id uuid.UUID) (*uuid.UUID, error) {
	var campaignID *uuid.UUID
	// A duplicate confirmation succeeds without waking the campaign twice.
	err := r.db.QueryRow(ctx, `
		WITH owned AS (
			SELECT v.unibox_email_id
			FROM unibox_sender_verifications v
			JOIN unibox_emails u ON u.id = v.unibox_email_id
			JOIN email_accounts ea ON ea.id = u.email_id
			WHERE ea.organization_id = $1 AND u.id = $2
		), resolved AS (
			UPDATE unibox_sender_verifications v SET resolved_at = NOW()
			FROM owned
			WHERE v.unibox_email_id = owned.unibox_email_id AND v.resolved_at IS NULL
			RETURNING v.campaign_id, v.contact_id
		)
		SELECT (
			SELECT c.id FROM resolved r
			JOIN campaigns c ON c.id = r.campaign_id AND c.organization_id = $1
			WHERE c.status = 'active' AND NOT EXISTS (
				SELECT 1 FROM unibox_sender_verifications other
				WHERE other.campaign_id = r.campaign_id AND other.contact_id = r.contact_id
				  AND other.resolved_at IS NULL AND other.unibox_email_id <> $2
			)
		) FROM owned`, orgID, id).Scan(&campaignID)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrEmailNotFound
	}
	return campaignID, err
}

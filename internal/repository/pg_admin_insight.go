package repository

import (
	"context"
	"fmt"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
)

// AdminInsightRepository holds the smaller cross-workspace reads the panel
// shows on existing pages: warmup admin actions, a
// workspace's API keys, workspace transfers and signup acquisition.
type AdminInsightRepository interface {
	// WarmupActions lists warmup_admin_actions newest first.
	WarmupActions(ctx context.Context, limit int) ([]models.AdminWarmupAction, error)
	// OrgAPIKeys lists a workspace's API keys, active first, never the hash.
	OrgAPIKeys(ctx context.Context, orgID uuid.UUID) ([]models.AdminOrgAPIKey, error)
	// ListTransfers lists export and import jobs across every workspace,
	// newest first, capped at limit.
	ListTransfers(ctx context.Context, limit int) ([]models.AdminTransferJob, error)
	// Acquisition reports where signups and paying customers of the last days
	// came from. source narrows it to one source key, or to "channel:<name>".
	Acquisition(ctx context.Context, days int, source string) (*models.AdminAcquisition, error)
}

type adminInsightRepository struct {
	db *db.DB
}

func NewAdminInsightRepository(d *db.DB) AdminInsightRepository {
	return &adminInsightRepository{db: d}
}

func (r *adminInsightRepository) WarmupActions(ctx context.Context, limit int) ([]models.AdminWarmupAction, error) {
	if limit <= 0 {
		limit = 100
	}
	const q = `
		SELECT a.id, a.admin_user_id, COALESCE(u.email, ''), a.email_account_id, COALESCE(ea.email, ''),
		       a.action, a.reason, a.created_at
		FROM warmup_admin_actions a
		LEFT JOIN users u ON u.id = a.admin_user_id
		LEFT JOIN email_accounts ea ON ea.id = a.email_account_id
		ORDER BY a.created_at DESC, a.id DESC
		LIMIT $1
	`
	rows, err := r.db.Query(ctx, q, limit)
	if err != nil {
		return nil, fmt.Errorf("admin insight: warmup actions: %w", err)
	}
	defer rows.Close()
	out := []models.AdminWarmupAction{}
	for rows.Next() {
		var row models.AdminWarmupAction
		if err := rows.Scan(
			&row.ID, &row.AdminUserID, &row.AdminEmail, &row.EmailAccountID, &row.Email,
			&row.Action, &row.Reason, &row.CreatedAt,
		); err != nil {
			return nil, fmt.Errorf("admin insight: warmup actions scan: %w", err)
		}
		out = append(out, row)
	}
	return out, rows.Err()
}

func (r *adminInsightRepository) OrgAPIKeys(ctx context.Context, orgID uuid.UUID) ([]models.AdminOrgAPIKey, error) {
	const q = `
		SELECT k.id, k.name, k.key_prefix, k.key_suffix, k.status, k.permissions,
		       k.user_id, COALESCE(u.email, ''), k.last_used_at, k.expires_at, k.revoked_at, k.created_at,
		       (SELECT COUNT(*) FROM api_key_usage_logs l
		        WHERE l.api_key_id = k.id AND l.created_at >= now() - interval '7 days')
		FROM api_keys k
		LEFT JOIN users u ON u.id = k.user_id
		WHERE k.organization_id = $1
		ORDER BY (k.status = 'active') DESC, k.created_at DESC
	`
	rows, err := r.db.Query(ctx, q, orgID)
	if err != nil {
		return nil, fmt.Errorf("admin insight: org api keys: %w", err)
	}
	defer rows.Close()
	out := []models.AdminOrgAPIKey{}
	for rows.Next() {
		var row models.AdminOrgAPIKey
		if err := rows.Scan(
			&row.ID, &row.Name, &row.KeyPrefix, &row.KeySuffix, &row.Status, &row.Permissions,
			&row.UserID, &row.UserEmail, &row.LastUsedAt, &row.ExpiresAt, &row.RevokedAt, &row.CreatedAt,
			&row.RequestsLast7d,
		); err != nil {
			return nil, fmt.Errorf("admin insight: org api keys scan: %w", err)
		}
		out = append(out, row)
	}
	return out, rows.Err()
}

func (r *adminInsightRepository) ListTransfers(ctx context.Context, limit int) ([]models.AdminTransferJob, error) {
	if limit <= 0 {
		limit = 100
	}
	const q = `
		SELECT j.kind, j.id, j.organization_id, COALESCE(o.name, ''), j.requested_by, COALESCE(u.email, ''),
		       j.status, j.groups, j.include_secrets, j.progress_percent, j.progress_stage,
		       j.archive_bytes, j.error_message, j.started_at, j.completed_at, j.expires_at, j.created_at
		FROM (
			SELECT 'export' AS kind, e.id, e.organization_id, e.requested_by, e.status, e.groups,
			       e.include_secrets, e.progress_percent::int AS progress_percent, e.progress_stage,
			       e.archive_bytes, e.error_message, e.started_at, e.completed_at, e.expires_at, e.created_at
			FROM org_export_jobs e
			UNION ALL
			SELECT 'import', i.id, i.organization_id, i.requested_by, i.status, i.groups,
			       false, i.progress_percent::int, i.progress_stage,
			       i.archive_bytes, i.error_message, i.started_at, i.completed_at, NULL::timestamptz, i.created_at
			FROM org_import_jobs i
		) j
		LEFT JOIN organizations o ON o.id = j.organization_id
		LEFT JOIN users u ON u.id = j.requested_by
		ORDER BY j.created_at DESC, j.id DESC
		LIMIT $1
	`
	rows, err := r.db.Query(ctx, q, limit)
	if err != nil {
		return nil, fmt.Errorf("admin insight: transfers: %w", err)
	}
	defer rows.Close()
	out := []models.AdminTransferJob{}
	for rows.Next() {
		var (
			row    models.AdminTransferJob
			status string
			groups []string
		)
		if err := rows.Scan(
			&row.Kind, &row.ID, &row.OrganizationID, &row.OrganizationName, &row.RequestedBy, &row.RequestedByEmail,
			&status, &groups, &row.IncludeSecrets, &row.ProgressPercent, &row.ProgressStage,
			&row.ArchiveBytes, &row.ErrorMessage, &row.StartedAt, &row.CompletedAt, &row.ExpiresAt, &row.CreatedAt,
		); err != nil {
			return nil, fmt.Errorf("admin insight: transfers scan: %w", err)
		}
		row.Status = models.OrgTransferStatus(status)
		row.Groups = make([]models.OrgDataGroup, 0, len(groups))
		for _, g := range groups {
			row.Groups = append(row.Groups, models.OrgDataGroup(g))
		}
		out = append(out, row)
	}
	return out, rows.Err()
}

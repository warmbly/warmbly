package repository

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
)

// WorkspaceObjectErasure is one object a deleted workspace left in the blob
// store: a campaign attachment or an email image. The rows that named it are
// already gone; this is the only record that the object is owed deletion.
type WorkspaceObjectErasure struct {
	ID             uuid.UUID
	OrganizationID uuid.UUID
	ObjectKey      string
	Attempts       int
}

// WorkspaceObjectErasureRepository is the erasure queue.
type WorkspaceObjectErasureRepository interface {
	// Claim leases up to limit due rows for one pass, so two backends never
	// work the same row at once.
	Claim(ctx context.Context, limit int, lease time.Duration) ([]WorkspaceObjectErasure, error)
	// Erase runs del while it holds the row, then removes it, and reports false when an import has taken the object back.
	Erase(ctx context.Context, id uuid.UUID, del func(context.Context) error) (bool, error)
	// Fail records why and when to try again.
	Fail(ctx context.Context, id uuid.UUID, cause string, retryAt time.Time) error
	// PendingOlderThan counts outstanding erasures older than d.
	PendingOlderThan(ctx context.Context, d time.Duration) (int, error)
}

type workspaceObjectErasureRepository struct {
	DB *db.DB
}

func NewWorkspaceObjectErasureRepository(database *db.DB) WorkspaceObjectErasureRepository {
	return &workspaceObjectErasureRepository{DB: database}
}

func (r *workspaceObjectErasureRepository) Claim(ctx context.Context, limit int, lease time.Duration) ([]WorkspaceObjectErasure, error) {
	if limit <= 0 {
		limit = 200
	}
	if lease <= 0 {
		lease = 5 * time.Minute
	}
	// SKIP LOCKED lets every backend run the job at once; pushing
	// next_attempt_at out by the lease releases a dead process's rows by the clock.
	query := `
		UPDATE workspace_object_erasures
		   SET next_attempt_at = now() + $2::interval
		 WHERE id IN (
		       SELECT id
		         FROM workspace_object_erasures
		        WHERE next_attempt_at <= now()
		        ORDER BY next_attempt_at
		        LIMIT $1
		          FOR UPDATE SKIP LOCKED
		 )
		RETURNING id, organization_id, object_key, attempts`
	params := []any{limit, lease.String()}

	rows, err := r.DB.Query(ctx, query, params...)
	if err != nil {
		db.CaptureError(err, query, params, "query")
		return nil, err
	}
	defer rows.Close()

	var out []WorkspaceObjectErasure
	for rows.Next() {
		var e WorkspaceObjectErasure
		if err := rows.Scan(&e.ID, &e.OrganizationID, &e.ObjectKey, &e.Attempts); err != nil {
			db.CaptureError(err, query, params, "scan")
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

func (r *workspaceObjectErasureRepository) Erase(ctx context.Context, id uuid.UUID, del func(context.Context) error) (bool, error) {
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer tx.Rollback(ctx)
	// An import that restores the object holds this row until it commits, so the row is skipped rather than waited for.
	var held bool
	err = tx.QueryRow(ctx, `SELECT true FROM workspace_object_erasures WHERE id = $1 FOR UPDATE SKIP LOCKED`, id).Scan(&held)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if err := del(ctx); err != nil {
		return false, err
	}
	if _, err := tx.Exec(ctx, `DELETE FROM workspace_object_erasures WHERE id = $1`, id); err != nil {
		return false, err
	}
	return true, tx.Commit(ctx)
}

// WithdrawWorkspaceObjectErasure cancels the deletion owed for a key an import is about to write, inside its transaction.
// A savepoint keeps a failure here from aborting the import.
func WithdrawWorkspaceObjectErasure(ctx context.Context, tx pgx.Tx, key string) error {
	return pgx.BeginFunc(ctx, tx, func(sp pgx.Tx) error {
		_, err := sp.Exec(ctx, `DELETE FROM workspace_object_erasures WHERE object_key = $1`, key)
		return err
	})
}

func (r *workspaceObjectErasureRepository) Fail(ctx context.Context, id uuid.UUID, cause string, retryAt time.Time) error {
	cause = truncateRunes(cause, 500)
	query := `
		UPDATE workspace_object_erasures
		   SET attempts = attempts + 1, last_error = $2, next_attempt_at = $3
		 WHERE id = $1
	`
	params := []any{id, cause, retryAt}
	if _, err := r.DB.Exec(ctx, query, params...); err != nil {
		db.CaptureError(err, query, params, "exec")
		return err
	}
	return nil
}

func (r *workspaceObjectErasureRepository) PendingOlderThan(ctx context.Context, d time.Duration) (int, error) {
	query := `SELECT count(*) FROM workspace_object_erasures WHERE created_at < now() - $1::interval`
	var n int
	if err := r.DB.QueryRow(ctx, query, d.String()).Scan(&n); err != nil {
		db.CaptureError(err, query, []any{d.String()}, "queryrow")
		return 0, err
	}
	return n, nil
}

// workspaceObjectCandidates lists every key the workspaces' campaign
// attachments and email images name, with the workspace that names it and, for
// an attachment, whether the campaign in its key is one of that workspace's own.
const workspaceObjectCandidates = `
	SELECT c.organization_id, x.s3_key,
	       EXISTS (SELECT 1 FROM campaigns k
	                WHERE k.organization_id = c.organization_id
	                  AND k.id::text = split_part(x.s3_key, '/', 2))
	  FROM campaign_attachments x
	  JOIN campaigns c ON c.id = x.campaign_id
	 WHERE c.organization_id = ANY($1)
	UNION ALL
	SELECT i.organization_id, i.storage_key, false
	  FROM email_images i
	 WHERE i.organization_id = ANY($1)`

// lockWorkspaceCampaigns takes the workspaces' campaigns FOR UPDATE, the one
// row lock that conflicts with the FOR KEY SHARE an attachment insert takes on
// its campaign. Committed uploads are then visible to the next statement, a
// running one is waited for, and a later one waits for the delete and fails its
// foreign key, so its handler removes the object it stored.
const lockWorkspaceCampaigns = `
	SELECT 1 FROM campaigns WHERE organization_id = ANY($1) ORDER BY id FOR UPDATE`

// EnqueueWorkspaceObjectErasures records the objects owed deletion for the
// workspaces in orgIDs, inside the caller's transaction, and returns how many
// were recorded. It must run BEFORE the delete: the rows naming the objects
// cascade away with the workspace.
//
// The caller must already hold the workspaces' organizations rows FOR UPDATE.
// That blocks new campaigns and new email images, whose foreign keys name the
// workspace; attachments name a campaign, so their campaigns are locked here
// before the keys are read, and the locks last until the delete commits.
//
// A row's key is data (an archive import or a bug could leave any string in
// it), so only a key under the workspace's own prefix is recorded:
// attachments/<one of its campaigns>/<name> or email-images/<it>/<name>.
// Campaign ids are unique on the instance, so such an object can belong to no
// other workspace, and a forged row can never delete someone else's file.
func EnqueueWorkspaceObjectErasures(ctx context.Context, tx pgx.Tx, orgIDs []uuid.UUID) (int, error) {
	if len(orgIDs) == 0 {
		return 0, nil
	}
	if _, err := tx.Exec(ctx, lockWorkspaceCampaigns, orgIDs); err != nil {
		db.CaptureError(err, lockWorkspaceCampaigns, []any{orgIDs}, "exec")
		return 0, err
	}
	rows, err := tx.Query(ctx, workspaceObjectCandidates, orgIDs)
	if err != nil {
		db.CaptureError(err, workspaceObjectCandidates, []any{orgIDs}, "query")
		return 0, err
	}
	var orgs []uuid.UUID
	var keys []string
	seen := map[string]bool{}
	for rows.Next() {
		var orgID uuid.UUID
		var key string
		var ownCampaign bool
		if err := rows.Scan(&orgID, &key, &ownCampaign); err != nil {
			rows.Close()
			db.CaptureError(err, workspaceObjectCandidates, []any{orgIDs}, "scan")
			return 0, err
		}
		if seen[key] || !workspaceOwnsObject(key, orgID, ownCampaign) {
			continue
		}
		seen[key] = true
		orgs = append(orgs, orgID)
		keys = append(keys, key)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		db.CaptureError(err, workspaceObjectCandidates, []any{orgIDs}, "rows")
		return 0, err
	}
	if len(keys) == 0 {
		return 0, nil
	}

	insert := `
		INSERT INTO workspace_object_erasures (organization_id, object_key)
		SELECT * FROM unnest($1::uuid[], $2::text[])`
	tag, err := tx.Exec(ctx, insert, orgs, keys)
	if err != nil {
		db.CaptureError(err, insert, []any{len(keys)}, "exec")
		return 0, err
	}
	return int(tag.RowsAffected()), nil
}

// workspaceOwnsObject reports whether key sits under orgID's own prefix, in
// the shape the product writes: attachments/<campaign>/<name>, whose campaign
// the caller has checked belongs to orgID (ownCampaign), or
// email-images/<orgID>/<name>.
func workspaceOwnsObject(key string, orgID uuid.UUID, ownCampaign bool) bool {
	parts := strings.Split(key, "/")
	if len(parts) != 3 {
		return false
	}
	switch name := parts[2]; name {
	case "", ".", "..":
		return false
	}
	switch parts[0] + "/" {
	case "attachments/":
		_, err := uuid.Parse(parts[1])
		return err == nil && ownCampaign
	case models.EmailImageKeyPrefix:
		return parts[1] == orgID.String()
	}
	return false
}

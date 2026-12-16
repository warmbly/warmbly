package repository

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
)

// PoolLinkRepository is the cloud side of pool link.
type PoolLinkRepository interface {
	CreateCode(ctx context.Context, deviceCodeHash, userCode string, req models.PoolLinkStartRequest, expiresAt time.Time) (*models.PoolLinkCode, error)
	GetCodeByUserCode(ctx context.Context, userCode string) (*models.PoolLinkCode, error)
	// ApproveCode stores the token for the next poll; false when the code is no longer pending.
	ApproveCode(ctx context.Context, userCode string, orgID, approvedBy, instanceID uuid.UUID, instanceToken string) (bool, error)
	DenyCode(ctx context.Context, userCode string) (bool, error)
	// ClaimCode hands the token out exactly once, clearing it in the same statement.
	ClaimCode(ctx context.Context, deviceCodeHash string) (*models.PoolLinkCode, string, error)
	DeleteExpiredCodes(ctx context.Context) error

	CreateInstance(ctx context.Context, inst *models.PoolLinkInstance, tokenHash string) error
	GetInstanceByTokenHash(ctx context.Context, tokenHash string) (*models.PoolLinkInstance, error)
	GetInstance(ctx context.Context, id uuid.UUID) (*models.PoolLinkInstance, error)
	ListInstances(ctx context.Context, orgID uuid.UUID) ([]models.PoolLinkInstance, error)
	TouchInstance(ctx context.Context, id uuid.UUID, version string) error
	RevokeInstance(ctx context.Context, id uuid.UUID) error
	// HasActiveInstance is what entitles a workspace to warm linked mailboxes for free.
	HasActiveInstance(ctx context.Context, orgID uuid.UUID) (bool, error)

	EnrollMailbox(ctx context.Context, m *models.PoolLinkMailbox) error
	RetainMailbox(ctx context.Context, instanceID, remoteID, accountID uuid.UUID) error
	GetMailboxByRemote(ctx context.Context, instanceID, remoteID uuid.UUID) (*models.PoolLinkMailbox, error)
	GetMailboxByAccount(ctx context.Context, accountID uuid.UUID) (*models.PoolLinkMailbox, error)
	ListMailboxes(ctx context.Context, instanceID uuid.UUID) ([]models.PoolLinkMailbox, error)
	ListReportMailboxes(ctx context.Context, instanceID uuid.UUID, remoteIDs []uuid.UUID) ([]models.PoolLinkMailbox, error)
	// ListStanding is every enrolled mailbox's warmup standing in one read.
	ListStanding(ctx context.Context, instanceID uuid.UUID) ([]models.PoolLinkMailboxStanding, error)
	DeleteMailbox(ctx context.Context, instanceID, remoteID uuid.UUID) error
	// TouchMailboxToken records when a managed mailbox last drew an access token.
	TouchMailboxToken(ctx context.Context, instanceID, remoteID uuid.UUID) error
	// ListAdoptableMailboxes includes Google domain grants and per-mailbox OAuth sign-ins not held by an instance.
	ListAdoptableMailboxes(ctx context.Context, orgID uuid.UUID, includeSMTPIMAP bool) ([]models.PoolLinkWorkspaceMailbox, error)
}

type poolLinkRepository struct {
	db             *pgxpool.Pool
	connectSession SessionConnector
}

func NewPoolLinkRepository(db *pgxpool.Pool, connector SessionConnector) PoolLinkRepository {
	return &poolLinkRepository{db: db, connectSession: requireSessionConnector(connector)}
}

const poolLinkCodeColumns = `id, user_code, instance_name, instance_url, instance_version, status, organization_id, instance_id, expires_at, created_at, remote_organization_id`

func scanPoolLinkCode(row pgx.Row) (*models.PoolLinkCode, error) {
	var c models.PoolLinkCode
	if err := row.Scan(&c.ID, &c.UserCode, &c.InstanceName, &c.InstanceURL, &c.InstanceVersion, &c.Status, &c.OrganizationID, &c.InstanceID, &c.ExpiresAt, &c.CreatedAt, &c.RemoteOrganizationID); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return &c, nil
}

func (r *poolLinkRepository) CreateCode(ctx context.Context, deviceCodeHash, userCode string, req models.PoolLinkStartRequest, expiresAt time.Time) (*models.PoolLinkCode, error) {
	query := `
		INSERT INTO pool_link_codes (device_code_hash, user_code, instance_name, instance_url, instance_version, expires_at, remote_organization_id)
		VALUES ($1, $2, $3, $4, $5, $6, $7)
		RETURNING ` + poolLinkCodeColumns
	c, err := scanPoolLinkCode(r.db.QueryRow(ctx, query, deviceCodeHash, userCode, req.InstanceName, req.InstanceURL, req.InstanceVersion, expiresAt, req.RemoteOrganizationID))
	if err != nil {
		db.CaptureError(err, query, nil, "queryrow")
		return nil, err
	}
	return c, nil
}

func (r *poolLinkRepository) GetCodeByUserCode(ctx context.Context, userCode string) (*models.PoolLinkCode, error) {
	query := `SELECT ` + poolLinkCodeColumns + ` FROM pool_link_codes WHERE user_code = $1 AND expires_at > NOW()`
	c, err := scanPoolLinkCode(r.db.QueryRow(ctx, query, userCode))
	if err != nil {
		db.CaptureError(err, query, []any{userCode}, "queryrow")
		return nil, err
	}
	return c, nil
}

func (r *poolLinkRepository) ApproveCode(ctx context.Context, userCode string, orgID, approvedBy, instanceID uuid.UUID, instanceToken string) (bool, error) {
	query := `
		UPDATE pool_link_codes
		SET status = 'approved', organization_id = $2, approved_by = $3, instance_id = $4, instance_token = $5
		WHERE user_code = $1 AND status = 'pending' AND expires_at > NOW()
	`
	tag, err := r.db.Exec(ctx, query, userCode, orgID, approvedBy, instanceID, instanceToken)
	if err != nil {
		db.CaptureError(err, query, nil, "exec")
		return false, err
	}
	return tag.RowsAffected() == 1, nil
}

func (r *poolLinkRepository) DenyCode(ctx context.Context, userCode string) (bool, error) {
	query := `UPDATE pool_link_codes SET status = 'denied' WHERE user_code = $1 AND status = 'pending'`
	tag, err := r.db.Exec(ctx, query, userCode)
	if err != nil {
		db.CaptureError(err, query, []any{userCode}, "exec")
		return false, err
	}
	return tag.RowsAffected() == 1, nil
}

func (r *poolLinkRepository) ClaimCode(ctx context.Context, deviceCodeHash string) (*models.PoolLinkCode, string, error) {
	// The token comes from the locked pre-update row; RETURNING would only see the cleared value.
	query := `
		WITH picked AS (
			SELECT id, instance_token
			FROM pool_link_codes
			WHERE device_code_hash = $1 AND status = 'approved' AND expires_at > NOW()
			FOR UPDATE
		), claimed AS (
			UPDATE pool_link_codes p
			SET status = 'claimed', instance_token = NULL
			FROM picked
			WHERE p.id = picked.id
			RETURNING p.id, p.user_code, p.instance_name, p.instance_url, p.instance_version, p.status, p.organization_id, p.instance_id, p.expires_at, p.created_at, p.remote_organization_id, picked.instance_token AS token
		)
		SELECT id, user_code, instance_name, instance_url, instance_version, status, organization_id, instance_id, expires_at, created_at, remote_organization_id, COALESCE(token, '') FROM claimed
		UNION ALL
		SELECT ` + poolLinkCodeColumns + `, '' FROM pool_link_codes
		WHERE device_code_hash = $1 AND expires_at > NOW() AND NOT EXISTS (SELECT 1 FROM claimed)
		LIMIT 1
	`
	var c models.PoolLinkCode
	var token string
	err := r.db.QueryRow(ctx, query, deviceCodeHash).Scan(&c.ID, &c.UserCode, &c.InstanceName, &c.InstanceURL, &c.InstanceVersion, &c.Status, &c.OrganizationID, &c.InstanceID, &c.ExpiresAt, &c.CreatedAt, &c.RemoteOrganizationID, &token)
	if err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, "", nil
		}
		db.CaptureError(err, query, nil, "queryrow")
		return nil, "", err
	}
	// The claimed row reports its new status; the caller wants "approved".
	if token != "" {
		c.Status = models.PoolLinkCodeApproved
	}
	return &c, token, nil
}

// DeleteExpiredCodes blanks the plaintext instance token on any expired row and
// removes rows old enough to be of no interest. The two are separate on
// purpose: an approved code the instance never came back for would otherwise
// keep a usable bearer token in plaintext for as long as the row survived,
// which is what "held only between approval and the next poll" rules out. The
// instance itself stays, listed under Settings > Linked instances, where it can
// be revoked.
func (r *poolLinkRepository) DeleteExpiredCodes(ctx context.Context) error {
	query := `UPDATE pool_link_codes SET instance_token = NULL WHERE instance_token IS NOT NULL AND expires_at < NOW()`
	if _, err := r.db.Exec(ctx, query); err != nil {
		db.CaptureError(err, query, nil, "exec")
		return err
	}
	_, err := r.db.Exec(ctx, `DELETE FROM pool_link_codes WHERE expires_at < NOW() - INTERVAL '1 day'`)
	return err
}

const poolLinkInstanceColumns = `id, organization_id, name, url, version, created_by, created_at, last_seen_at, revoked_at, remote_organization_id`

func scanPoolLinkInstance(row pgx.Row) (*models.PoolLinkInstance, error) {
	var i models.PoolLinkInstance
	if err := row.Scan(&i.ID, &i.OrganizationID, &i.Name, &i.URL, &i.Version, &i.CreatedBy, &i.CreatedAt, &i.LastSeenAt, &i.RevokedAt, &i.RemoteOrganizationID); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return &i, nil
}

var ErrCloudWorkspaceLinked = errors.New("cloud workspace already has an active link")

func (r *poolLinkRepository) CreateInstance(ctx context.Context, inst *models.PoolLinkInstance, tokenHash string) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	// Serialize approvals per Cloud workspace, including checks against legacy links.
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, inst.OrganizationID.String()); err != nil {
		return err
	}
	var linked bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM pool_link_instances WHERE organization_id = $1 AND revoked_at IS NULL)`, inst.OrganizationID).Scan(&linked); err != nil {
		return err
	}
	if linked {
		return ErrCloudWorkspaceLinked
	}
	query := `INSERT INTO pool_link_instances (id, organization_id, name, url, version, token_hash, created_by, remote_organization_id)
 VALUES ($1, $2, $3, $4, $5, $6, $7, $8) RETURNING created_at`
	if err := tx.QueryRow(ctx, query, inst.ID, inst.OrganizationID, inst.Name, inst.URL, inst.Version, tokenHash, inst.CreatedBy, inst.RemoteOrganizationID).Scan(&inst.CreatedAt); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

func (r *poolLinkRepository) GetInstanceByTokenHash(ctx context.Context, tokenHash string) (*models.PoolLinkInstance, error) {
	// A link stops working once the member who approved it is banned from signing in.
	query := `SELECT ` + poolLinkInstanceColumns + ` FROM pool_link_instances WHERE token_hash = $1 AND revoked_at IS NULL
		AND NOT EXISTS (SELECT 1 FROM users u WHERE u.id = pool_link_instances.created_by AND (u.ban_scope & 1) <> 0)`
	i, err := scanPoolLinkInstance(r.db.QueryRow(ctx, query, tokenHash))
	if err != nil {
		db.CaptureError(err, query, nil, "queryrow")
		return nil, err
	}
	return i, nil
}

func (r *poolLinkRepository) GetInstance(ctx context.Context, id uuid.UUID) (*models.PoolLinkInstance, error) {
	query := `SELECT ` + poolLinkInstanceColumns + ` FROM pool_link_instances WHERE id = $1`
	i, err := scanPoolLinkInstance(r.db.QueryRow(ctx, query, id))
	if err != nil {
		db.CaptureError(err, query, []any{id}, "queryrow")
		return nil, err
	}
	return i, nil
}

func (r *poolLinkRepository) ListInstances(ctx context.Context, orgID uuid.UUID) ([]models.PoolLinkInstance, error) {
	query := `
		SELECT i.id, i.organization_id, i.name, i.url, i.version, i.created_by, i.created_at, i.last_seen_at, i.revoked_at, i.remote_organization_id,
		       (SELECT COUNT(*) FROM pool_link_mailboxes m WHERE m.instance_id = i.id)
		FROM pool_link_instances i
		WHERE i.organization_id = $1 AND i.revoked_at IS NULL
		ORDER BY i.created_at
	`
	rows, err := r.db.Query(ctx, query, orgID)
	if err != nil {
		db.CaptureError(err, query, []any{orgID}, "query")
		return nil, err
	}
	defer rows.Close()
	out := []models.PoolLinkInstance{}
	for rows.Next() {
		var i models.PoolLinkInstance
		if err := rows.Scan(&i.ID, &i.OrganizationID, &i.Name, &i.URL, &i.Version, &i.CreatedBy, &i.CreatedAt, &i.LastSeenAt, &i.RevokedAt, &i.RemoteOrganizationID, &i.MailboxCount); err != nil {
			return nil, err
		}
		out = append(out, i)
	}
	return out, rows.Err()
}

func (r *poolLinkRepository) TouchInstance(ctx context.Context, id uuid.UUID, version string) error {
	// last_seen_at is a display value; a minute's resolution spares a write per call.
	query := `UPDATE pool_link_instances SET last_seen_at = NOW(), version = CASE WHEN $2 = '' THEN version ELSE $2 END
		WHERE id = $1 AND (last_seen_at IS NULL OR last_seen_at < NOW() - INTERVAL '1 minute' OR ($2 <> '' AND version IS DISTINCT FROM $2))`
	_, err := r.db.Exec(ctx, query, id, version)
	return err
}

func (r *poolLinkRepository) RevokeInstance(ctx context.Context, id uuid.UUID) error {
	query := `UPDATE pool_link_instances SET revoked_at = NOW() WHERE id = $1 AND revoked_at IS NULL`
	if _, err := r.db.Exec(ctx, query, id); err != nil {
		db.CaptureError(err, query, []any{id}, "exec")
		return err
	}
	// Redirects Cloud served for the instance end with its link.
	release := `DELETE FROM domain_redirects WHERE linked_instance_id = $1`
	if _, err := r.db.Exec(ctx, release, id); err != nil {
		db.CaptureError(err, release, []any{id}, "exec")
		return err
	}
	return nil
}

func (r *poolLinkRepository) HasActiveInstance(ctx context.Context, orgID uuid.UUID) (bool, error) {
	var ok bool
	query := `SELECT EXISTS (SELECT 1 FROM pool_link_instances WHERE organization_id = $1 AND revoked_at IS NULL)`
	if err := r.db.QueryRow(ctx, query, orgID).Scan(&ok); err != nil {
		db.CaptureError(err, query, []any{orgID}, "queryrow")
		return false, err
	}
	return ok, nil
}

// ErrPoolLinkInstanceRevoked refuses an enrollment on a link that has ended.
var ErrPoolLinkInstanceRevoked = errors.New("pool link instance revoked")

// EnrollMailbox share-locks the live instance row, so it commits before a concurrent revoke or is refused after it.
func (r *poolLinkRepository) EnrollMailbox(ctx context.Context, m *models.PoolLinkMailbox) error {
	query := `
		INSERT INTO pool_link_mailboxes (instance_id, remote_id, email_account_id, managed, executor)
		SELECT i.id, $2, $3, $4, $5 FROM pool_link_instances i
		 WHERE i.id = $1 AND i.revoked_at IS NULL
		   FOR SHARE
		RETURNING enrolled_at
	`
	err := r.db.QueryRow(ctx, query, m.InstanceID, m.RemoteID, m.EmailAccountID, m.Managed, string(m.Executor.OrCloud())).Scan(&m.EnrolledAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrPoolLinkInstanceRevoked
	}
	if err != nil {
		db.CaptureError(err, query, nil, "queryrow")
		return err
	}
	return nil
}

func (r *poolLinkRepository) RetainMailbox(ctx context.Context, instanceID, remoteID, accountID uuid.UUID) error {
	tag, err := r.db.Exec(ctx, `UPDATE pool_link_mailboxes SET managed=true WHERE instance_id=$1 AND remote_id=$2 AND email_account_id=$3`, instanceID, remoteID, accountID)
	if err == nil && tag.RowsAffected() != 1 {
		return errors.New("Cloud mailbox association changed")
	}
	return err
}

func scanPoolLinkMailbox(row pgx.Row) (*models.PoolLinkMailbox, error) {
	var m models.PoolLinkMailbox
	if err := row.Scan(&m.InstanceID, &m.RemoteID, &m.EmailAccountID, &m.EnrolledAt, &m.Managed, &m.LastTokenAt, &m.Executor); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return &m, nil
}

func (r *poolLinkRepository) GetMailboxByRemote(ctx context.Context, instanceID, remoteID uuid.UUID) (*models.PoolLinkMailbox, error) {
	query := `SELECT instance_id, remote_id, email_account_id, enrolled_at, managed, last_token_at, executor FROM pool_link_mailboxes WHERE instance_id = $1 AND remote_id = $2`
	m, err := scanPoolLinkMailbox(r.db.QueryRow(ctx, query, instanceID, remoteID))
	if err != nil {
		db.CaptureError(err, query, nil, "queryrow")
		return nil, err
	}
	return m, nil
}

func (r *poolLinkRepository) GetMailboxByAccount(ctx context.Context, accountID uuid.UUID) (*models.PoolLinkMailbox, error) {
	query := `SELECT instance_id, remote_id, email_account_id, enrolled_at, managed, last_token_at, executor FROM pool_link_mailboxes WHERE email_account_id = $1`
	m, err := scanPoolLinkMailbox(r.db.QueryRow(ctx, query, accountID))
	if err != nil {
		db.CaptureError(err, query, []any{accountID}, "queryrow")
		return nil, err
	}
	return m, nil
}

func (r *poolLinkRepository) ListMailboxes(ctx context.Context, instanceID uuid.UUID) ([]models.PoolLinkMailbox, error) {
	query := `SELECT instance_id, remote_id, email_account_id, enrolled_at, managed, last_token_at, executor FROM pool_link_mailboxes WHERE instance_id = $1 ORDER BY enrolled_at`
	rows, err := r.db.Query(ctx, query, instanceID)
	if err != nil {
		db.CaptureError(err, query, []any{instanceID}, "query")
		return nil, err
	}
	defer rows.Close()
	out := []models.PoolLinkMailbox{}
	for rows.Next() {
		var m models.PoolLinkMailbox
		if err := rows.Scan(&m.InstanceID, &m.RemoteID, &m.EmailAccountID, &m.EnrolledAt, &m.Managed, &m.LastTokenAt, &m.Executor); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func (r *poolLinkRepository) ListStanding(ctx context.Context, instanceID uuid.UUID) ([]models.PoolLinkMailboxStanding, error) {
	// The pool row when there is one; otherwise a quarantine or block the
	// address still holds, so a mailbox that left the pool keeps its standing.
	// Neither is healthy: no hold is in force, and the instance must not keep one.
	query := `
		SELECT m.remote_id, COALESCE(s.health_state, 'healthy'), s.pool_type, s.last_health_reason,
		       COALESCE(s.last_health_score, 0), s.blocked_until, s.last_health_evaluated_at,
		       m.executor, CASE WHEN m.executor = 'instance' THEN '` + models.PoolLinkPausedCredentialRequired + `' ELSE '' END
		  FROM pool_link_mailboxes m
		  LEFT JOIN LATERAL (
		        SELECT st.* FROM (
		            SELECT wpp.health_state::text AS health_state,
		                   -- Linked instances know free and premium; a Premium pool slot reads as premium.
		                   CASE WHEN wp.pool_type = 'top' THEN 'premium' ELSE wp.pool_type::text END AS pool_type,
		                   wpp.last_health_reason, wpp.last_health_score, wpp.blocked_until,
		                   wpp.last_health_evaluated_at
		              FROM warmup_pool_participants wpp
		              JOIN warmup_pools wp ON wp.id = wpp.pool_id
		             WHERE wpp.email_account_id = m.email_account_id
		            UNION ALL
		            SELECT l.health_state, NULL, l.last_health_reason, l.last_health_score,
		                   l.blocked_until, l.recorded_at
		              FROM email_accounts a
		              JOIN warmup_reputation_ledger l
		                ON l.organization_id = a.organization_id AND l.email = lower(btrim(a.email))
		             WHERE a.id = m.email_account_id
		               AND l.health_state IN ('quarantined', 'blocked')
		               AND (l.blocked_until IS NULL OR l.blocked_until > NOW())
		               AND NOT EXISTS (
		                   SELECT 1 FROM warmup_pool_participants x WHERE x.email_account_id = m.email_account_id)
		        ) st
		         ORDER BY ` + warmupStandingRankSQL("st.health_state") + ` DESC
		         LIMIT 1
		  ) s ON true
		 WHERE m.instance_id = $1
	`
	rows, err := r.db.Query(ctx, query, instanceID)
	if err != nil {
		db.CaptureError(err, query, []any{instanceID}, "query")
		return nil, err
	}
	defer rows.Close()
	out := []models.PoolLinkMailboxStanding{}
	for rows.Next() {
		var st models.PoolLinkMailboxStanding
		var h models.WarmupHealthInfo
		var poolType, reason *string
		if err := rows.Scan(&st.RemoteID, &h.State, &poolType, &reason, &h.Score, &h.BlockedUntil, &h.EvaluatedAt, &st.Executor, &st.Paused); err != nil {
			return nil, err
		}
		if poolType != nil {
			h.PoolType = *poolType
		}
		if reason != nil {
			h.Reason = *reason
		}
		st.Health = &h
		out = append(out, st)
	}
	return out, rows.Err()
}

func (r *poolLinkRepository) DeleteMailbox(ctx context.Context, instanceID, remoteID uuid.UUID) error {
	query := `DELETE FROM pool_link_mailboxes WHERE instance_id = $1 AND remote_id = $2`
	if _, err := r.db.Exec(ctx, query, instanceID, remoteID); err != nil {
		db.CaptureError(err, query, nil, "exec")
		return err
	}
	return nil
}

func (r *poolLinkRepository) TouchMailboxToken(ctx context.Context, instanceID, remoteID uuid.UUID) error {
	_, err := r.db.Exec(ctx, `UPDATE pool_link_mailboxes SET last_token_at = NOW() WHERE instance_id = $1 AND remote_id = $2`, instanceID, remoteID)
	return err
}

func (r *poolLinkRepository) ListAdoptableMailboxes(ctx context.Context, orgID uuid.UUID, includeSMTPIMAP bool) ([]models.PoolLinkWorkspaceMailbox, error) {
	query := `
		SELECT a.id, a.email, a.name, a.provider, a.status, a.mail_host
		FROM email_accounts a
		WHERE a.organization_id = $1
		  AND a.status = 'active'
		  AND (a.provider IN ('gmail', 'outlook') OR ($2 AND a.provider = 'smtp_imap'))
		  AND (a.auth_method <> 'delegated' OR a.provider = 'gmail')
		  AND NOT EXISTS (SELECT 1 FROM pool_link_mailboxes m WHERE m.email_account_id = a.id)
		ORDER BY a.created_at
	`
	rows, err := r.db.Query(ctx, query, orgID, includeSMTPIMAP)
	if err != nil {
		db.CaptureError(err, query, []any{orgID}, "query")
		return nil, err
	}
	defer rows.Close()
	out := []models.PoolLinkWorkspaceMailbox{}
	for rows.Next() {
		var m models.PoolLinkWorkspaceMailbox
		if err := rows.Scan(&m.ID, &m.Email, &m.Name, &m.Provider, &m.Status, &m.MailHost); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

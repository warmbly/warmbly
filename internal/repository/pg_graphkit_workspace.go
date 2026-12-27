package repository

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/warmbly/warmbly/internal/models"
)

var ErrGraphKitWorkspaceConflict = errors.New("check the connected GraphKit and Warmbly workspaces before connecting again")

type GraphKitWorkspaces struct{ Pool *pgxpool.Pool }

type GraphKitPlan struct {
	OrgID       uuid.UUID `json:"organization_id"`
	WorkspaceID uuid.UUID `json:"workspace_id,omitzero"`
	Social      bool      `json:"social"`
	Mailboxes   bool      `json:"mailboxes"`
	Available   bool      `json:"-"`
}

type GraphKitWorkspace struct {
	GraphKitPlan
	GrantID, UserID, ConnectionID       uuid.UUID
	Name, Cursor                        string
	AccountToken, AgentToken            []byte
	Active, Retired, Synced, SocialOnly bool
	ConnectedAt                         *time.Time
	UpdatedAt                           time.Time
}

type graphKitReader interface {
	QueryRow(context.Context, string, ...any) pgx.Row
}

// Existing managed accounts and separate links keep their original upstream.
func graphKitPlan(ctx context.Context, q graphKitReader, orgID, grantID uuid.UUID) (GraphKitPlan, error) {
	out := GraphKitPlan{OrgID: orgID}
	err := q.QueryRow(ctx, `SELECT COALESCE(c.workspace_id,$2::uuid),
		CASE WHEN c.grant_id=$4 THEN c.social_enabled ELSE COALESCE(c.social_enabled,false) OR (
		  NOT EXISTS (SELECT 1 FROM social_workspaces WHERE organization_id=$1 AND mode<>'none')
		  AND NOT EXISTS (SELECT 1 FROM graphkit_workspace_connections WHERE organization_id=$1 AND kind='social')) END,
		CASE WHEN c.grant_id=$4 THEN c.mailboxes_enabled ELSE COALESCE(c.mailboxes_enabled,false) OR
		  NOT EXISTS (SELECT 1 FROM mailbox_vendor_connections WHERE organization_id=$1 AND vendor='graphkit' AND status='active') END,
		EXISTS (SELECT 1 FROM oauth_applications WHERE id=$3 AND status='workspace_bound' AND suspended_at IS NULL)
		FROM organizations o LEFT JOIN graphkit_workspace_connections c ON c.organization_id=o.id AND c.kind='workspace'
		WHERE o.id=$1`, orgID, uuid.Nil, models.GraphKitWorkspaceApplicationID, grantID).Scan(&out.WorkspaceID, &out.Social, &out.Mailboxes, &out.Available)
	return out, err
}

func (r GraphKitWorkspaces) Plan(ctx context.Context, orgID uuid.UUID) (GraphKitPlan, error) {
	return graphKitPlan(ctx, r.Pool, orgID, uuid.Nil)
}

func (r GraphKitWorkspaces) PlanForGrant(ctx context.Context, orgID, grantID uuid.UUID) (GraphKitPlan, error) {
	return graphKitPlan(ctx, r.Pool, orgID, grantID)
}

func (r GraphKitWorkspaces) Save(ctx context.Context, c GraphKitWorkspace) error {
	tx, err := r.Pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if _, err = tx.Exec(ctx, `SELECT 1 FROM organizations WHERE id=$1 FOR NO KEY UPDATE`, c.OrgID); err != nil {
		return err
	}
	plan, err := graphKitPlan(ctx, tx, c.OrgID, c.GrantID)
	if err != nil {
		return err
	}
	if !plan.Available || plan.WorkspaceID != uuid.Nil && plan.WorkspaceID != c.WorkspaceID || plan.Social != c.Social || plan.Mailboxes != c.Mailboxes {
		return ErrGraphKitWorkspaceConflict
	}
	// A setup retry keeps the original grant's services. Reconnecting issues a fresh grant.
	tag, err := tx.Exec(ctx, `INSERT INTO graphkit_workspace_connections AS c
		(organization_id,grant_id,workspace_id,connection_id,workspace_name,account_token_encrypted,agent_token_encrypted,social_enabled,mailboxes_enabled)
		SELECT $1,$2,$3,$4,$5,$6,$7,$8,$9 FROM oauth_access_grants g
		WHERE g.organization_id=$1 AND g.id=$2 AND g.user_id=$10 AND g.application_id=$11 AND `+grantIsLiveAs+`
		ON CONFLICT (organization_id,kind) DO UPDATE SET grant_id=excluded.grant_id,workspace_name=excluded.workspace_name,
		account_token_encrypted=excluded.account_token_encrypted, agent_token_encrypted=excluded.agent_token_encrypted,
		social_enabled=excluded.social_enabled,mailboxes_enabled=excluded.mailboxes_enabled,accounts_synced_at=NULL,updated_at=now()
		WHERE c.workspace_id=excluded.workspace_id AND c.connection_id=excluded.connection_id
		AND (c.grant_id<>excluded.grant_id OR (c.social_enabled,c.mailboxes_enabled)=(excluded.social_enabled,excluded.mailboxes_enabled))
		AND EXISTS (SELECT 1 FROM oauth_access_grants old WHERE old.id=c.grant_id AND old.organization_id=c.organization_id AND old.user_id=$10)`,
		c.OrgID, c.GrantID, c.WorkspaceID, c.ConnectionID, c.Name, c.AccountToken, c.AgentToken, c.Social, c.Mailboxes, c.UserID, models.GraphKitWorkspaceApplicationID)
	if err != nil {
		return err
	}
	if tag.RowsAffected() != 1 {
		return ErrGraphKitWorkspaceConflict
	}
	if c.Mailboxes {
		if _, err = saveGraphKitLink(ctx, tx, c.OrgID, c.UserID, c.Name, true); err != nil {
			return err
		}
	}
	if c.Social {
		if err = saveLinkedSocial(ctx, tx, c); err != nil {
			return err
		}
	}
	return tx.Commit(ctx)
}

func saveLinkedSocial(ctx context.Context, tx pgx.Tx, c GraphKitWorkspace) error {
	_, err := tx.Exec(ctx, `INSERT INTO social_workspaces (organization_id,mode,workspace_name,linked_at,updated_at)
		VALUES ($1,'linked',$2,now(),now()) ON CONFLICT (organization_id) DO UPDATE SET mode='linked',workspace_name=excluded.workspace_name,
		linked_at=COALESCE(social_workspaces.linked_at,now()),link_session_id=NULL,updated_at=now()`, c.OrgID, c.Name)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `UPDATE social_actions SET graphkit_receipt_after=now()
		WHERE organization_id=$1 AND status='failed' AND error_code='link_ended'
		AND (graphkit_connection_id=$2 OR (graphkit_workspace_id=$3 AND graphkit_social_only=$4))`,
		c.OrgID, c.ConnectionID, c.WorkspaceID, c.SocialOnly)
	return err
}

func (r GraphKitWorkspaces) SaveSocial(ctx context.Context, c GraphKitWorkspace) error {
	tx, err := r.Pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if _, err = tx.Exec(ctx, `SELECT 1 FROM organizations WHERE id=$1 FOR NO KEY UPDATE`, c.OrgID); err != nil {
		return err
	}
	plan, err := graphKitPlan(ctx, tx, c.OrgID, uuid.Nil)
	if err != nil {
		return err
	}
	if !plan.Available || !plan.Social {
		return ErrGraphKitWorkspaceConflict
	}
	tag, err := tx.Exec(ctx, `INSERT INTO graphkit_workspace_connections
		(organization_id,kind,social_user_id,workspace_id,connection_id,workspace_name,account_token_encrypted,social_enabled,mailboxes_enabled)
		VALUES ($1,'social',$2,$3,$4,$5,$6,true,false) ON CONFLICT DO NOTHING`,
		c.OrgID, c.UserID, c.WorkspaceID, c.ConnectionID, c.Name, c.AccountToken)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return ErrGraphKitWorkspaceConflict
	}
	if err = saveLinkedSocial(ctx, tx, c); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

// Check the granting member and application on every use, including background jobs.
func (r GraphKitWorkspaces) Get(ctx context.Context, orgID uuid.UUID) (*GraphKitWorkspace, error) {
	return getGraphKitWorkspace(ctx, r.Pool, orgID, false)
}

func (r GraphKitWorkspaces) Social(ctx context.Context, orgID uuid.UUID) (*GraphKitWorkspace, error) {
	return getGraphKitWorkspace(ctx, r.Pool, orgID, true)
}

type GraphKitSocialTarget struct {
	AccountID, ConversationID uuid.UUID
	SessionID, Channel        string
}

func (r GraphKitWorkspaces) PairedSocialTarget(ctx context.Context, orgID, userID uuid.UUID, target GraphKitSocialTarget) (bool, error) {
	c, err := r.Get(ctx, orgID)
	if err != nil || c == nil || !c.Active || !c.Social || c.UserID != userID {
		return false, err
	}
	var paired bool
	err = r.Pool.QueryRow(ctx, `SELECT EXISTS (
		SELECT 1 FROM graphkit_workspace_connections c
		JOIN social_accounts a ON a.organization_id=c.organization_id AND a.billing_mode='linked' AND a.removed_at IS NULL
		WHERE c.organization_id=$1 AND c.kind='workspace' AND c.social_enabled AND c.connection_id=$2 AND c.grant_id=$3
		  AND ($4='' OR a.channel=$4) AND (
			a.id=NULLIF($5::uuid,'00000000-0000-0000-0000-000000000000') OR
			EXISTS (SELECT 1 FROM social_conversations v WHERE v.organization_id=$1 AND v.id=NULLIF($6::uuid,'00000000-0000-0000-0000-000000000000')
				AND v.social_account_id=a.id AND v.channel=a.channel) OR
			EXISTS (SELECT 1 FROM social_connect_sessions s WHERE s.organization_id=$1 AND s.id=NULLIF($7,'')
				AND s.kind='reconnect' AND s.account_id=a.id AND s.channel=a.channel)
		  ))`, orgID, c.ConnectionID, c.GrantID, target.Channel, target.AccountID, target.ConversationID, target.SessionID).Scan(&paired)
	return paired, err
}

func getGraphKitWorkspace(ctx context.Context, q graphKitReader, orgID uuid.UUID, social bool) (*GraphKitWorkspace, error) {
	c := GraphKitWorkspace{GraphKitPlan: GraphKitPlan{OrgID: orgID}}
	var member models.OrganizationMember
	var banned, usable bool
	var scopes uint64
	err := q.QueryRow(ctx, `SELECT COALESCE(c.grant_id,$3),c.workspace_id,c.connection_id,c.workspace_name,c.account_token_encrypted,c.agent_token_encrypted,
		c.social_enabled,c.mailboxes_enabled,c.events_cursor,c.accounts_synced_at IS NOT NULL,COALESCE(g.user_id,c.social_user_id,$3),COALESCE(g.scopes,0),
		CASE WHEN c.kind='social' THEN m.user_id IS NULL ELSE g.id IS NULL OR NOT (`+grantIsLiveAs+`) END,
		COALESCE(a.suspended_at IS NULL AND a.status='workspace_bound',false), c.kind='social',
		COALESCE(m.role,''),COALESCE(m.permissions,0),COALESCE(m.access_scope,''),
		COALESCE((u.ban_scope & 1) <> 0,true),g.created_at,c.updated_at
		FROM graphkit_workspace_connections c LEFT JOIN oauth_access_grants g ON g.id=c.grant_id AND g.organization_id=c.organization_id AND g.application_id=$2
		LEFT JOIN oauth_applications a ON a.id=$2
		LEFT JOIN users u ON u.id=COALESCE(g.user_id,c.social_user_id) LEFT JOIN organization_members m ON m.organization_id=c.organization_id AND m.user_id=u.id
		WHERE c.organization_id=$1 AND CASE WHEN $4 THEN c.social_enabled ELSE c.kind='workspace' END`,
		orgID, models.GraphKitWorkspaceApplicationID, uuid.Nil, social).Scan(&c.GrantID, &c.WorkspaceID, &c.ConnectionID, &c.Name, &c.AccountToken, &c.AgentToken,
		&c.Social, &c.Mailboxes, &c.Cursor, &c.Synced, &c.UserID, &scopes, &c.Retired, &usable, &c.SocialOnly, &member.Role, &member.Permissions, &member.AccessScope, &banned, &c.ConnectedAt, &c.UpdatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	c.Active = !c.Retired && usable && !banned && member.Role != ""
	if c.SocialOnly {
		c.Active = c.Active && !member.IsRestricted() && member.HasPermission(models.PermManageEmails) && member.HasPermission(models.PermManageBilling)
	} else {
		c.Active = c.Active && models.CanUseGraphKitWorkspace(&member, scopes)
	}
	return &c, nil
}

// A zero source names the instance's partner.
type SocialSource struct {
	ConnectionID, GrantID, WorkspaceID uuid.UUID
	SocialOnly                         bool
}

func (c *GraphKitWorkspace) SocialSource() SocialSource {
	if c == nil {
		return SocialSource{}
	}
	return SocialSource{ConnectionID: c.ConnectionID, GrantID: c.GrantID, WorkspaceID: c.WorkspaceID, SocialOnly: c.SocialOnly}
}

func lockSocialSource(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, expected SocialSource) error {
	if _, err := tx.Exec(ctx, `SELECT 1 FROM organizations WHERE id=$1 FOR NO KEY UPDATE`, orgID); err != nil {
		return err
	}
	current, err := getGraphKitWorkspace(ctx, tx, orgID, true)
	if err != nil {
		return err
	}
	if current.SocialSource() != expected || current != nil && !current.Active {
		return ErrGraphKitWorkspaceConflict
	}
	return nil
}

// Only the reconciler walks organizations. Credential reads and cursor updates remain tenant-scoped.
func (r GraphKitWorkspaces) Page(ctx context.Context, after uuid.UUID) ([]uuid.UUID, error) {
	rows, err := r.Pool.Query(ctx, `SELECT DISTINCT organization_id FROM graphkit_workspace_connections WHERE organization_id>$1 ORDER BY organization_id LIMIT 100`, after)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
}

func (r GraphKitWorkspaces) MarkSynced(ctx context.Context, c *GraphKitWorkspace) error {
	_, err := r.Pool.Exec(ctx, `UPDATE graphkit_workspace_connections SET accounts_synced_at=now() WHERE organization_id=$1 AND connection_id=$2
		AND grant_id IS NOT DISTINCT FROM $3 AND social_enabled`, c.OrgID, c.ConnectionID, c.grant())
	return err
}

func (r GraphKitWorkspaces) SetCursor(ctx context.Context, c *GraphKitWorkspace, after string) error {
	_, err := r.Pool.Exec(ctx, `UPDATE graphkit_workspace_connections SET events_cursor=$5 WHERE organization_id=$1 AND connection_id=$2
		AND grant_id IS NOT DISTINCT FROM $3 AND events_cursor=$4`, c.OrgID, c.ConnectionID, c.grant(), c.Cursor, after)
	return err
}

type GraphKitReceipt struct {
	ID           uuid.UUID
	ConnectionID uuid.UUID
	ActionID     *string
	Reference    string
}

// A new link may read only historical receipts for the same workspace and link type.
func (r GraphKitWorkspaces) ClaimReceipts(ctx context.Context, c *GraphKitWorkspace, limit int) ([]GraphKitReceipt, error) {
	rows, err := r.Pool.Query(ctx, `WITH due AS (
		SELECT a.id FROM social_actions a
		JOIN graphkit_workspace_connections c ON c.organization_id=a.organization_id AND c.connection_id=$2
		WHERE a.organization_id=$1 AND c.grant_id IS NOT DISTINCT FROM $3 AND a.graphkit_connection_id IS NOT NULL
		AND (a.graphkit_connection_id=c.connection_id OR
			(c.social_enabled AND a.graphkit_workspace_id=c.workspace_id AND a.graphkit_social_only=(c.kind='social')))
		AND a.status='failed' AND a.error_code='link_ended' AND a.graphkit_receipt_after<=now()
		ORDER BY a.graphkit_receipt_after,a.id LIMIT $4 FOR UPDATE OF a SKIP LOCKED
	) UPDATE social_actions a SET graphkit_receipt_after=now()+interval '5 minutes'
		FROM due WHERE a.organization_id=$1 AND a.id=due.id
		RETURNING a.id,a.graphkit_connection_id,a.graphkit_id,a.reference`, c.OrgID, c.ConnectionID, c.grant(), limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[GraphKitReceipt])
}

// A reservation that never reached GraphKit has no receipt. Reconnecting the original pair checks it again.
func (r GraphKitWorkspaces) ReceiptAbsent(ctx context.Context, c *GraphKitWorkspace, row GraphKitReceipt) error {
	_, err := r.Pool.Exec(ctx, `UPDATE social_actions a SET graphkit_receipt_after=NULL
		WHERE a.organization_id=$1 AND a.graphkit_connection_id=$2 AND a.id=$3 AND a.graphkit_id IS NOT DISTINCT FROM $4
		AND a.status='failed' AND a.error_code='link_ended'
		AND EXISTS (SELECT 1 FROM graphkit_workspace_connections c WHERE c.organization_id=$1 AND c.connection_id=$5
			AND c.grant_id IS NOT DISTINCT FROM $6 AND c.updated_at=$7)`,
		c.OrgID, row.ConnectionID, row.ID, row.ActionID, c.ConnectionID, c.grant(), c.UpdatedAt)
	return err
}

func (c *GraphKitWorkspace) grant() *uuid.UUID {
	if c.GrantID == uuid.Nil {
		return nil
	}
	return &c.GrantID
}

type GraphKitAccess uint8

const (
	GraphKitSocial GraphKitAccess = iota + 1
	GraphKitMailboxes
	GraphKitAll
)

// Use the locked row's flags so a delayed event never retires a replacement or a separate link.
func (r GraphKitWorkspaces) Release(ctx context.Context, c *GraphKitWorkspace, area GraphKitAccess, observedAt *time.Time) error {
	retire := area == GraphKitAll || (area == GraphKitSocial && c.SocialOnly)
	social, mailboxes := retire || area == GraphKitSocial, retire || area == GraphKitMailboxes
	tx, err := r.Pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if _, err = tx.Exec(ctx, `SELECT 1 FROM organizations WHERE id=$1 FOR NO KEY UPDATE`, c.OrgID); err != nil {
		return err
	}
	var hasSocial, hasMailboxes bool
	var updatedAt time.Time
	err = tx.QueryRow(ctx, `SELECT social_enabled,mailboxes_enabled,updated_at FROM graphkit_workspace_connections
		WHERE organization_id=$1 AND connection_id=$2 AND grant_id IS NOT DISTINCT FROM $3 FOR UPDATE`,
		c.OrgID, c.ConnectionID, c.grant()).Scan(&hasSocial, &hasMailboxes, &updatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	// A stale observation must retry from the same cursor. An explicit unlink still wins.
	if observedAt != nil && !updatedAt.Equal(*observedAt) {
		return ErrGraphKitWorkspaceConflict
	}
	if retire && c.GrantID != uuid.Nil {
		if _, err = tx.Exec(ctx, `UPDATE oauth_access_grants SET revoked_at=now(),revoked_reason='client_revoked'
			WHERE id=$1 AND organization_id=$2 AND application_id=$3 AND revoked_at IS NULL`,
			c.GrantID, c.OrgID, models.GraphKitWorkspaceApplicationID); err != nil {
			return err
		}
	}
	if retire {
		_, err = tx.Exec(ctx, `DELETE FROM graphkit_workspace_connections WHERE organization_id=$1 AND connection_id=$2`, c.OrgID, c.ConnectionID)
	} else {
		err = tx.QueryRow(ctx, `UPDATE graphkit_workspace_connections SET social_enabled=social_enabled AND NOT $3,
			mailboxes_enabled=mailboxes_enabled AND NOT $4,updated_at=now() WHERE organization_id=$1 AND connection_id=$2
			RETURNING updated_at`, c.OrgID, c.ConnectionID, social, mailboxes).Scan(&updatedAt)
	}
	if err != nil {
		return err
	}
	if social && hasSocial {
		if _, err = tx.Exec(ctx, `UPDATE social_workspaces SET mode='none',workspace_name=NULL,linked_at=NULL,link_session_id=NULL,updated_at=now() WHERE organization_id=$1 AND mode='linked'`, c.OrgID); err != nil {
			return err
		}
		// The link ended without a final per-action receipt. Never claim these steps were delivered or cancelled.
		if _, err = tx.Exec(ctx, `UPDATE social_actions SET status='failed', error_code='link_ended', completed_at=now(), updated_at=now(),
			graphkit_receipt_after=now()+interval '1 minute',graphkit_workspace_id=$3,graphkit_social_only=$4
			WHERE organization_id=$1 AND graphkit_connection_id=$2 AND status IN ('pending','queued','running')`, c.OrgID, c.ConnectionID, c.WorkspaceID, c.SocialOnly); err != nil {
			return err
		}
		if _, err = retireLinkedAccounts(ctx, tx, c.OrgID); err != nil {
			return err
		}
	}
	if mailboxes && hasMailboxes {
		if _, err = tx.Exec(ctx, `UPDATE mailbox_vendor_connections SET status='invalid',last_error='Reconnect your GraphKit workspace.',updated_at=now()
			WHERE organization_id=$1 AND vendor='graphkit'`, c.OrgID); err != nil {
			return err
		}
	}
	if err = tx.Commit(ctx); err != nil {
		return err
	}
	// The next event on this page must see this commit, never a later rebind.
	c.UpdatedAt = updatedAt
	c.Social, c.Mailboxes = hasSocial && !social, hasMailboxes && !mailboxes
	return nil
}

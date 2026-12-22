package repository

import (
	"context"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
)

// SocialDemandGroup is a batch of routed next steps. Contact identities stay in Warmbly.
type SocialDemandGroup struct {
	Channel, Action, Zone string
	Bound                 uuid.UUID
	Due                   time.Time
	AllocationOnly        bool // A zero preview replaces an earlier projection even without eligible leads.
}

// Include live accounts even after the last campaign detaches. GraphKit needs an empty replacement then.
func (r *socialRepository) DemandOrganizations(ctx context.Context, after uuid.UUID) ([]uuid.UUID, error) {
	rows, err := r.db.Query(ctx, `SELECT DISTINCT organization_id FROM social_accounts
 WHERE removed_at IS NULL AND organization_id>$1 ORDER BY organization_id LIMIT 100`, after)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var ids []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		ids = append(ids, id)
	}
	return ids, rows.Err()
}

type socialDemandSnapshotKey struct{}

func (r *socialRepository) demandReader(ctx context.Context) sendResultDB {
	if tx, ok := ctx.Value(socialDemandSnapshotKey{}).(pgx.Tx); ok {
		return tx
	}
	return r.db
}

// Publication needs an ordered generation. Read-only previews only need the
// account, source and campaign inputs to belong to the same snapshot.
func (r *socialRepository) WithSocialDemandSnapshot(ctx context.Context, org uuid.UUID, publish bool, collect func(context.Context, SocialSource, int64) error) error {
	read := func(tx pgx.Tx, generation int64) error {
		current, err := getGraphKitWorkspace(ctx, tx, org, true)
		if err != nil {
			return err
		}
		if current != nil && !current.Active {
			return ErrGraphKitWorkspaceConflict
		}
		return collect(context.WithValue(ctx, socialDemandSnapshotKey{}, tx), current.SocialSource(), generation)
	}
	opts := pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}
	if !publish {
		return pgx.BeginTxFunc(ctx, r.db.Pool, opts, func(tx pgx.Tx) error { return read(tx, 0) })
	}
	pool, err := r.db.SessionLocks()
	if err != nil {
		return err
	}
	if pool == nil {
		pool = r.db.Pool
	}
	conn, err := pool.Acquire(ctx)
	if err != nil {
		return err
	}
	var unlocked bool
	defer func() {
		if conn == nil {
			return
		}
		if unlocked {
			conn.Release()
			return
		}
		// If lock ownership is uncertain, close the session instead of returning it to the pool.
		closeCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		_ = conn.Hijack().Close(closeCtx)
	}()

	// A lock taken inside the first SELECT would let a waiter capture an older snapshot before it waits.
	key := "social-demand:" + org.String()
	if _, err := conn.Exec(ctx, `SELECT pg_advisory_lock(hashtextextended($1, 0))`, key); err != nil {
		return err
	}
	// A pooler's direct credential is only for session locks. Capture the
	// snapshot with the application role, reusing the connection without a pooler.
	begin := conn.BeginTx
	if pool != r.db.Pool {
		begin = r.db.Pool.BeginTx
	}
	tx, err := begin(ctx, opts)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	var captured time.Time
	var live bool
	err = tx.QueryRow(ctx, `SELECT statement_timestamp(), EXISTS(
 SELECT 1 FROM social_accounts WHERE organization_id=$1 AND removed_at IS NULL)`, org).Scan(&captured, &live)
	if err != nil {
		return err
	}
	// The first read fixes the snapshot. Release the lock on its owning
	// session before doing the expensive reads on the application transaction.
	if err := conn.QueryRow(ctx, `SELECT pg_advisory_unlock(hashtextextended($1, 0))`, key).Scan(&unlocked); err != nil {
		return err
	}
	if !unlocked {
		return errors.New("social demand snapshot lost its workspace lock")
	}
	if pool != r.db.Pool {
		conn.Release()
		conn = nil
	}
	if !live {
		return nil
	}
	if err := read(tx, captured.UnixMicro()); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

func (r *socialRepository) DemandCampaigns(ctx context.Context, org, preview uuid.UUID) ([]models.Campaign, error) {
	rows, err := r.demandReader(ctx).Query(ctx, `SELECT `+CAMPAIGN_SELECT+` FROM campaigns
 WHERE organization_id=$1 AND (($2='00000000-0000-0000-0000-000000000000'::uuid AND status='active') OR id=$2)
 AND EXISTS(SELECT 1 FROM campaign_social_accounts cs JOIN social_accounts sa ON sa.id=cs.social_account_id
 WHERE cs.campaign_id=campaigns.id AND sa.organization_id=$1 AND sa.removed_at IS NULL)
 ORDER BY id`, org, preview)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []models.Campaign
	for rows.Next() {
		var c models.Campaign
		if err := getCampaign(rows, &c); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

type SocialAllocationKey struct {
	AccountID, CampaignID uuid.UUID
	Action                string
}

type QueuedSocialAllocation struct {
	GraphKitID, Name, Priority, Mode string
	Weight, Slots                    int
}

// Accepted work stays with the original sender even after the last sender
// detaches. Never use these rows to assign additional leads.
func (r *socialRepository) QueuedSocialAllocations(ctx context.Context, org, connection, preview, account uuid.UUID) (map[SocialAllocationKey]QueuedSocialAllocation, error) {
	rows, err := r.demandReader(ctx).Query(ctx, `SELECT DISTINCT sa.id,c.id,a.type,sa.graphkit_id,c.name,c.priority,c.allocation_mode,c.allocation_weight,c.reserved_slots
 FROM social_actions a
 JOIN campaigns c ON c.organization_id=a.organization_id AND c.id=a.campaign_id
 JOIN social_accounts sa ON sa.organization_id=a.organization_id AND sa.id=a.social_account_id AND sa.channel=a.channel AND sa.removed_at IS NULL
 WHERE a.organization_id=$1 AND a.status IN ('queued','running')
 AND a.graphkit_connection_id IS NOT DISTINCT FROM NULLIF($2::uuid,$5)
 AND ($3::uuid=$5 OR (c.id=$3 AND sa.id=$4))`, org, connection, preview, account, uuid.Nil)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[SocialAllocationKey]QueuedSocialAllocation)
	for rows.Next() {
		var key SocialAllocationKey
		var policy QueuedSocialAllocation
		if err := rows.Scan(&key.AccountID, &key.CampaignID, &key.Action, &policy.GraphKitID, &policy.Name, &policy.Priority, &policy.Mode, &policy.Weight, &policy.Slots); err != nil {
			return nil, err
		}
		out[key] = policy
	}
	return out, rows.Err()
}

// Route leads with the same hold, suppression, branch and company rules as dispatch.
func (r *socialRepository) SocialDemand(ctx context.Context, org, campaign, previewAccount uuid.UUID, until time.Time) (map[SocialDemandGroup]int, error) {
	groups := map[SocialDemandGroup]int{}
	q := r.demandReader(ctx)
	steps, err := q.Query(ctx, `SELECT id, action->'social'->>'channel',action->'social'->>'action'
 FROM sequences WHERE campaign_id=$1 AND organization_id=$2 AND kind='action' AND action->>'type'='social'
 AND action->'social'->>'channel' IS NOT NULL AND action->'social'->>'action' IS NOT NULL`, campaign, org)
	if err != nil {
		return nil, err
	}
	defer steps.Close()
	targets := map[uuid.UUID]SocialDemandGroup{}
	for steps.Next() {
		var id uuid.UUID
		var g SocialDemandGroup
		if err := steps.Scan(&id, &g.Channel, &g.Action); err != nil {
			return nil, err
		}
		if models.SocialActionOn(g.Channel, g.Action) {
			targets[id] = g
			// A preview must replace the last projection even when no new steps qualify.
			if previewAccount != uuid.Nil {
				g.Bound, g.AllocationOnly = previewAccount, true
				groups[g] = 0
			}
		}
	}
	if err := steps.Err(); err != nil || len(targets) == 0 {
		return groups, err
	}
	router, err := loadCampaignRouter(ctx, q, campaign)
	if err != nil || router == nil {
		return groups, err
	}
	// Pick the same sticky account per channel as StickyAccount, including an
	// accepted action whose contact state has not caught up yet.
	const extra = `, COALESCE(c.location_timezone,''),
 ARRAY(SELECT i.channel || ':' || COALESCE(i.consent_basis,'') FROM contact_social_identities i WHERE i.organization_id=$3 AND i.contact_id=cl.contact_id AND i.normalized<>''),
 ARRAY(SELECT a.sequence_id FROM social_actions a WHERE a.organization_id=$3 AND a.campaign_id=$1 AND a.contact_id=cl.contact_id AND a.sequence_id IS NOT NULL
 AND a.status IN ('queued','running','succeeded')),
 ARRAY(SELECT DISTINCT ON (b.channel) b.channel || ':' || b.social_account_id::text
 FROM (
   SELECT s.channel, s.social_account_id, 0 AS rank, s.bound_at AS at
   FROM social_contact_state s
   WHERE s.organization_id=$3 AND s.campaign_id=$1 AND s.contact_id=cl.contact_id AND s.bound_at IS NOT NULL
   UNION ALL
   SELECT a.channel, a.social_account_id, 1, a.created_at
   FROM social_actions a
   WHERE a.organization_id=$3 AND a.campaign_id=$1 AND a.contact_id=cl.contact_id AND a.graphkit_id IS NOT NULL
   UNION ALL
   SELECT s.channel, s.social_account_id, CASE WHEN s.connected_at IS NOT NULL THEN 2 ELSE 3 END,
          COALESCE(s.connected_at,s.invite_sent_at,s.updated_at)
   FROM social_contact_state s
   WHERE s.organization_id=$3 AND s.contact_id=cl.contact_id AND (s.connected_at IS NOT NULL OR s.invite_pending)
 ) b
 JOIN campaign_social_accounts cs ON cs.campaign_id=$1 AND cs.social_account_id=b.social_account_id
 JOIN social_accounts sa ON sa.id=b.social_account_id AND sa.organization_id=$3 AND sa.removed_at IS NULL
 AND sa.channel=b.channel
 ORDER BY b.channel,b.rank,b.at)`
	rows, err := q.Query(ctx, routedLeadsQuery(extra, " AND outreach.organization_id=$3 AND c.organization_id=$3"), campaign, config.CampaignSendMaxAttempts, org)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var in routeInput
		var zone string
		var contact uuid.UUID
		var identities []string
		var queued []uuid.UUID
		var bound []string
		if err := rows.Scan(&contact, &in.addedAt, &in.sender, &in.lastSeq, &in.sentAt, &in.openedAt, &in.clickedAt, &in.repliedAt, &in.replyClass, &in.aiLabel, &in.replyIntent, &in.sentIDs, &in.hasReplied, &in.hasBooked,
			&in.pausedAt, &in.pausedUntil, &in.pauseReason, &in.pauseSource, &in.socialConnectedAt, &in.socialInvitePending, &in.socialReplyChannels, &in.socialReplyAts, &in.socialOpenProfile, &in.deferredSteps, &in.deferredUntil, &zone, &identities, &queued, &bound); err != nil {
			return nil, err
		}
		res := router.route(campaign, contact, in)
		if res.Target == nil || res.WaitUntil != nil || res.Hold != nil && res.Hold.Until == nil || slices.Contains(queued, *res.Target) {
			continue
		}
		group, ok := targets[*res.Target]
		if !ok || !slices.ContainsFunc(identities, func(identity string) bool {
			basis, match := strings.CutPrefix(identity, group.Channel+":")
			return match && (!models.SocialChannelSpecs[group.Channel].ConsentRequired || models.ConsentBasisFor(group.Channel, basis))
		}) {
			continue
		}
		group.Zone = zone
		if res.DueAt != nil && res.DueAt.After(router.now) {
			if !res.DueAt.Before(until) {
				continue
			}
			group.Due = res.DueAt.Truncate(time.Minute)
		}
		for _, binding := range bound {
			if id, ok := strings.CutPrefix(binding, group.Channel+":"); ok {
				group.Bound, _ = uuid.Parse(id)
				break
			}
		}
		groups[group]++
	}
	return groups, rows.Err()
}

func (r *socialRepository) SocialFollowUp(ctx context.Context, req models.SocialStepRequest, sender uuid.UUID) (bool, error) {
	var follow bool
	err := r.db.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM social_contact_state s
 WHERE s.organization_id=$1 AND s.contact_id=$2 AND s.social_account_id=$3 AND s.channel=$4
 AND (s.connected_at IS NOT NULL OR s.last_message_at IS NOT NULL OR s.invite_sent_at IS NOT NULL))`, req.OrganizationID, req.ContactID, sender, req.Step.Channel).Scan(&follow)
	return follow, err
}

func (r *socialRepository) SocialCampaignNames(ctx context.Context, org uuid.UUID, ids []uuid.UUID) (map[string]string, error) {
	rows, err := r.db.Query(ctx, `SELECT id,name FROM campaigns WHERE organization_id=$1 AND id=ANY($2)`, org, ids)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]string{}
	for rows.Next() {
		var id uuid.UUID
		var name string
		if err := rows.Scan(&id, &name); err != nil {
			return nil, err
		}
		out[id.String()] = name
	}
	return out, rows.Err()
}

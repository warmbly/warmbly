package repository

import (
	"context"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
)

// PremiumPoolCandidate is a mailbox shaped for a Premium pool slot, with the
// evidence the sweep ranks and judges it on.
type PremiumPoolCandidate struct {
	ID             uuid.UUID
	OrganizationID uuid.UUID
	Preference     string
	Admitted       bool
	MajorDelivered int
	MajorSpam      int
	Sends7d        int
}

// InboxRate is the share of its big-three deliveries that reached the inbox, 0 with none.
func (c PremiumPoolCandidate) InboxRate() float64 {
	if c.MajorDelivered == 0 {
		return 0
	}
	return 100 * float64(c.MajorDelivered-c.MajorSpam) / float64(c.MajorDelivered)
}

// Qualifies applies the Premium pool bar, holding a member to the lower exit rate.
func (c PremiumPoolCandidate) Qualifies() bool {
	if c.Preference == models.PremiumPoolPreferenceNever || c.MajorDelivered < models.WarmupPlacementMinSample {
		return false
	}
	bar := config.WarmupTopEnterInboxRate
	if c.Admitted {
		bar = config.WarmupTopExitInboxRate
	}
	return c.InboxRate() >= bar
}

// PremiumPoolFlow is the new warmup threads one tier sent another over a window.
type PremiumPoolFlow struct {
	SenderTier    string `json:"sender_tier"`
	RecipientTier string `json:"recipient_tier"`
	Threads       int    `json:"threads"`
	Arrived       int    `json:"arrived"`
}

// PremiumPoolTierStat is one tier's membership and big-three placement over a window.
type PremiumPoolTierStat struct {
	Tier           string `json:"tier"`
	Members        int    `json:"members"`
	MajorDelivered int    `json:"major_delivered"`
	MajorSpam      int    `json:"major_spam"`
}

// PremiumPoolRepository is the Premium pool's admission state and the tier traffic readout.
type PremiumPoolRepository interface {
	// Organizations are the workspaces with a size, a plan that includes one, or a member.
	Organizations(ctx context.Context) ([]uuid.UUID, error)
	// Admitted maps every mailbox holding a slot to its workspace.
	Admitted(ctx context.Context) (map[uuid.UUID]uuid.UUID, error)
	// Candidates are the mailboxes of orgIDs shaped for a slot: Google or
	// Microsoft, warming in a paid tier for the minimum age, healthy, in good standing.
	Candidates(ctx context.Context, orgIDs []uuid.UUID) ([]PremiumPoolCandidate, error)
	// Apply gives admit a slot and takes it from release, moving their pool membership with it.
	Apply(ctx context.Context, admit, release []uuid.UUID) error
	// SetPreference records the owner's say over one mailbox's slot; false when the mailbox is not the workspace's.
	SetPreference(ctx context.Context, orgID, mailboxID uuid.UUID, preference string) (bool, error)
	Flows(ctx context.Context, since time.Time) ([]PremiumPoolFlow, error)
	TierStats(ctx context.Context, since time.Time) ([]PremiumPoolTierStat, error)
}

type premiumPoolRepository struct {
	db *pgxpool.Pool
}

func NewPremiumPoolRepository(db *pgxpool.Pool) PremiumPoolRepository {
	return &premiumPoolRepository{db: db}
}

func (r *premiumPoolRepository) Organizations(ctx context.Context) ([]uuid.UUID, error) {
	rows, err := r.db.Query(ctx, `
		SELECT s.organization_id
		  FROM subscriptions s
		  LEFT JOIN plans p ON p.id = COALESCE(s.managed_plan_id, s.plan_id)
		 WHERE s.organization_id IS NOT NULL
		   AND (s.premium_pool_size > 0 OR COALESCE(p.premium_pool_included, 0) > 0)
		UNION
		SELECT DISTINCT organization_id FROM email_accounts
		 WHERE warmup_top_admitted_at IS NOT NULL AND organization_id IS NOT NULL`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []uuid.UUID
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

func (r *premiumPoolRepository) Admitted(ctx context.Context) (map[uuid.UUID]uuid.UUID, error) {
	rows, err := r.db.Query(ctx, `
		SELECT id, COALESCE(organization_id, '00000000-0000-0000-0000-000000000000')
		  FROM email_accounts WHERE warmup_top_admitted_at IS NOT NULL`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[uuid.UUID]uuid.UUID)
	for rows.Next() {
		var id, org uuid.UUID
		if err := rows.Scan(&id, &org); err != nil {
			return nil, err
		}
		out[id] = org
	}
	return out, rows.Err()
}

// premiumPoolShapeSQL is everything but the placement bar: the mailbox kind,
// its standing in a paid tier and its workspace.
var premiumPoolShapeSQL = `
		ea.status = 'active' AND ea.seed_scope IS NULL
		AND ea.warmup_pool_type = 'premium'
		AND ea.warmup IS NOT NULL AND ea.warmup_paused_at IS NULL
		AND (ea.provider IN ('gmail', 'outlook')
		     OR ea.mail_host IN ('google_workspace', 'gmail', 'microsoft365', 'outlook'))
		AND wp.pool_type IN ('premium', 'top')
		AND wpp.participant_role = 'sender_receiver'
		AND wpp.health_state = 'healthy' AND wpp.blocked_at IS NULL
		AND wpp.joined_at <= NOW() - make_interval(days => ` + fmt.Sprint(config.WarmupTopMinMemberDays) + `)
		AND o.risk_state IN ('trusted', 'watch')
		AND NOT EXISTS (SELECT 1 FROM cloud_link_mailboxes clm WHERE clm.email_account_id = ea.id)
		AND NOT ` + instanceExecutedSQL("ea.id")

func (r *premiumPoolRepository) Candidates(ctx context.Context, orgIDs []uuid.UUID) ([]PremiumPoolCandidate, error) {
	if len(orgIDs) == 0 {
		return nil, nil
	}
	rows, err := r.db.Query(ctx, `
		SELECT ea.id, ea.organization_id, ea.warmup_top_preference, ea.warmup_top_admitted_at IS NOT NULL,
		       pe.major, pe.major_spam,
		       COALESCE((SELECT SUM(d.count) FROM daily_email_counts d
		                  WHERE d.email_account_id = ea.id AND d.date >= CURRENT_DATE - 7), 0)
		  FROM email_accounts ea
		  JOIN organizations o ON o.id = ea.organization_id
		  JOIN warmup_pool_participants wpp ON wpp.email_account_id = ea.id
		  JOIN warmup_pools wp ON wp.id = wpp.pool_id
		  CROSS JOIN LATERAL (`+placementEvidenceSQL("ea.id", "NOW() - make_interval(days => $2)")+`) pe
		 WHERE ea.organization_id = ANY($1::uuid[]) AND `+premiumPoolShapeSQL,
		orgIDs, models.WarmupPlacementWindowDays)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PremiumPoolCandidate
	for rows.Next() {
		var c PremiumPoolCandidate
		if err := rows.Scan(&c.ID, &c.OrganizationID, &c.Preference, &c.Admitted, &c.MajorDelivered, &c.MajorSpam, &c.Sends7d); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

func (r *premiumPoolRepository) Apply(ctx context.Context, admit, release []uuid.UUID) error {
	if len(admit) == 0 && len(release) == 0 {
		return nil
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if len(release) > 0 {
		if _, err := tx.Exec(ctx, `UPDATE email_accounts SET warmup_top_admitted_at = NULL WHERE id = ANY($1::uuid[])`, release); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE warmup_pool_participants SET pool_id = $2 WHERE email_account_id = ANY($1::uuid[]) AND pool_id = $3`,
			release, models.WarmupPoolPremiumID, models.WarmupPoolTopID); err != nil {
			return err
		}
	}
	if len(admit) > 0 {
		// Respect a Never preference saved after candidate selection.
		if _, err := tx.Exec(ctx, `WITH admitted AS (
			UPDATE email_accounts SET warmup_top_admitted_at = NOW()
			 WHERE id = ANY($1::uuid[]) AND warmup_top_admitted_at IS NULL
			   AND warmup_pool_type = 'premium' AND warmup_top_preference <> 'never'
			 RETURNING id
		)
		UPDATE warmup_pool_participants SET pool_id = $2
		 WHERE email_account_id IN (SELECT id FROM admitted) AND pool_id = $3`,
			admit, models.WarmupPoolTopID, models.WarmupPoolPremiumID); err != nil {
			return err
		}
	}
	return tx.Commit(ctx)
}

func (r *premiumPoolRepository) SetPreference(ctx context.Context, orgID, mailboxID uuid.UUID, preference string) (bool, error) {
	tag, err := r.db.Exec(ctx, `UPDATE email_accounts SET warmup_top_preference = $3, updated_at = NOW()
		WHERE id = $2 AND organization_id = $1`, orgID, mailboxID, preference)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() == 1, nil
}

// tierSQL is each pool participant's current tier.
const tierSQL = `SELECT wpp.email_account_id AS id, wp.pool_type::text AS t
	FROM warmup_pool_participants wpp JOIN warmup_pools wp ON wp.id = wpp.pool_id`

func (r *premiumPoolRepository) Flows(ctx context.Context, since time.Time) ([]PremiumPoolFlow, error) {
	rows, err := r.db.Query(ctx, `
		WITH tier AS (`+tierSQL+`)
		SELECT st.t, rt.t, COUNT(*), COUNT(*) FILTER (WHERE wt.consumed_at IS NOT NULL)
		  FROM warmup_tokens wt
		  JOIN tier st ON st.id = wt.sender_account_id
		  JOIN tier rt ON rt.id = wt.recipient_account_id
		 WHERE wt.created_at >= $1 AND wt.sent_message_id <> '' AND `+newThreadSQL("wt")+`
		 GROUP BY 1, 2 ORDER BY 1, 2`, since)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PremiumPoolFlow
	for rows.Next() {
		var f PremiumPoolFlow
		if err := rows.Scan(&f.SenderTier, &f.RecipientTier, &f.Threads, &f.Arrived); err != nil {
			return nil, err
		}
		out = append(out, f)
	}
	return out, rows.Err()
}

func (r *premiumPoolRepository) TierStats(ctx context.Context, since time.Time) ([]PremiumPoolTierStat, error) {
	rows, err := r.db.Query(ctx, `
		WITH tier AS (`+tierSQL+`),
		members AS (SELECT t, COUNT(*) AS n FROM tier GROUP BY 1),
		placed AS (
			SELECT st.t,
			       COUNT(*) FILTER (WHERE `+recipientGroupSQL("rec")+` <> 'other') AS major,
			       COUNT(*) FILTER (WHERE `+recipientGroupSQL("rec")+` <> 'other'
			                          AND (wr.first_landing = 'spam' OR wr.landed_spam OR sr.id IS NOT NULL)) AS major_spam
			  FROM warmup_received wr
			  JOIN email_accounts rec ON rec.id = wr.email_account_id
			  JOIN tier st ON st.id = wr.sender_account_id
			  LEFT JOIN warmup_spam_reports sr
			    ON sr.reporter_account_id = wr.email_account_id AND sr.message_id = wr.message_id
			   AND sr.report_type = 'spam_placement'
			 WHERE wr.created_at >= $1 AND wr.message_id <> ''
			   AND `+trustedReporterSQL("wr.email_account_id")+`
			   AND (wr.first_landing IN ('inbox','tabs','spam') OR wr.landed_spam OR sr.id IS NOT NULL)
			 GROUP BY 1)
		SELECT m.t, m.n, COALESCE(p.major, 0), COALESCE(p.major_spam, 0)
		  FROM members m LEFT JOIN placed p ON p.t = m.t ORDER BY 1`, since)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PremiumPoolTierStat
	for rows.Next() {
		var s PremiumPoolTierStat
		if err := rows.Scan(&s.Tier, &s.Members, &s.MajorDelivered, &s.MajorSpam); err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	return out, rows.Err()
}

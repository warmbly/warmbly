package repository

import (
	"context"
	"encoding/json"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/models"
)

const activeCampaignJoin = `
		FROM unnest($1::uuid[]) AS a(id)
		JOIN email_accounts ea ON ea.id = a.id
		LEFT JOIN campaigns c
		  ON c.status = 'active'
		 AND c.organization_id = ea.organization_id
		 AND (
			EXISTS (
				SELECT 1 FROM campaign_email_tags cet
				JOIN email_tags et ON et.tag_id = cet.tag_id
				WHERE cet.campaign_id = c.id AND et.email_id = a.id
			)
			OR EXISTS (
				SELECT 1 FROM campaign_senders cs
				WHERE cs.campaign_id = c.id AND cs.email_account_id = a.id AND cs.enabled
			)
			OR (
				ea.status = 'active' AND c.sender_strategy <> 'explicit'
				AND NOT EXISTS (SELECT 1 FROM campaign_email_tags cet2 WHERE cet2.campaign_id = c.id)
				AND NOT EXISTS (SELECT 1 FROM campaign_senders cs2 WHERE cs2.campaign_id = c.id AND cs2.enabled)
			)
		 )`

// Demand snapshots save a full routing walk per campaign on every mailbox claim.
func (r *campaignRepository) SenderPlans(ctx context.Context, org uuid.UUID, accounts []uuid.UUID, sharedOnly bool) (map[uuid.UUID]*models.CampaignSendPlan, error) {
	rows, err := resultDB(ctx, r.DB).Query(ctx, `
 WITH memberships AS (
 SELECT a.id AS account, c.id, count(*) OVER (PARTITION BY a.id) AS campaigns `+activeCampaignJoin+`
 WHERE c.organization_id=$2
 ), selected AS (SELECT DISTINCT id FROM memberships WHERE NOT $3::bool OR campaigns>1)
 SELECT c.id, s.plan
 FROM campaigns c JOIN selected ON c.id=selected.id
 LEFT JOIN campaign_send_plan_snapshots s ON s.campaign_id=c.id AND s.organization_id=c.organization_id
 AND s.computed_at>=c.updated_at AND s.computed_at>now()-interval '3 minutes'
 AND s.computed_at>=date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'
 WHERE c.organization_id=$2 AND c.status='active'`, accounts, org, sharedOnly)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	plans := make(map[uuid.UUID]*models.CampaignSendPlan)
	for rows.Next() {
		var id uuid.UUID
		var raw []byte
		if err := rows.Scan(&id, &raw); err != nil {
			return nil, err
		}
		var p *models.CampaignSendPlan
		if len(raw) > 0 {
			if err := json.Unmarshal(raw, &p); err != nil {
				return nil, err
			}
			if p != nil && len(p.Mailboxes) > 0 && p.Mailboxes[0].Demand == nil {
				p = nil
			}
		}
		plans[id] = p
	}
	return plans, rows.Err()
}

// A live reservation holds a slot before the task is stamped complete.
const senderBookedToday = `((` + campaignSendToday + `) OR (` + placementSendToday + `) OR (
    t.task_type='campaign' AND t.status<>'completed' AND t.send_released_at IS NULL
    AND EXISTS (SELECT 1 FROM campaign_contact_progress p WHERE p.dispatch_task_id=t.id
      AND p.dispatched_at>=date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC')
))`

type SenderUsage struct {
	Booked     int
	Warmup     int
	ByCampaign map[uuid.UUID]int
}

func (r *campaignRepository) SenderUsage(ctx context.Context, org uuid.UUID, ids []uuid.UUID) (map[uuid.UUID]SenderUsage, error) {
	rows, err := resultDB(ctx, r.DB).Query(ctx, `
  SELECT t.email_account_id,ct.campaign_id,t.task_type='warmup',count(*)
  FROM tasks t
  JOIN email_accounts ea ON ea.id=t.email_account_id AND ea.organization_id=$2
  LEFT JOIN campaign_tasks ct ON ct.task_id=t.id
  WHERE t.email_account_id=ANY($1) AND (
    `+senderBookedToday+` OR (t.task_type='warmup' AND t.status='completed'
      AND t.completed_at>=date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'))
  GROUP BY t.email_account_id,ct.campaign_id,t.task_type`, ids, org)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	usage := make(map[uuid.UUID]SenderUsage)
	for rows.Next() {
		var account uuid.UUID
		var campaign *uuid.UUID
		var warmup bool
		var count int
		if err := rows.Scan(&account, &campaign, &warmup, &count); err != nil {
			return nil, err
		}
		u := usage[account]
		if warmup {
			u.Warmup += count
		} else {
			u.Booked += count
			if campaign != nil {
				if u.ByCampaign == nil {
					u.ByCampaign = make(map[uuid.UUID]int)
				}
				u.ByCampaign[*campaign] += count
			}
		}
		usage[account] = u
	}
	return usage, rows.Err()
}

// Serialize the last slot even on a mailbox configured with a zero minimum gap.
type SenderAllowance struct {
	CampaignLimit int
	MailboxLimit  int
	Day           string
}

var ErrSenderShareClaimed = errors.New("mailbox allocation changed")

func (a SenderAllowance) claim(ctx context.Context, tx pgx.Tx, campaignID, senderID uuid.UUID) error {
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('sender-share:' || $1::text,0))`, senderID.String()); err != nil {
		return err
	}
	var ok bool
	err := tx.QueryRow(ctx, `
 SELECT (now() AT TIME ZONE 'UTC')::date=$5::text::date
  AND COUNT(*) FILTER (WHERE ct.campaign_id=$2)<$3
  AND COUNT(*)<$4
 FROM tasks t LEFT JOIN campaign_tasks ct ON ct.task_id=t.id
 WHERE t.email_account_id=$1 AND `+senderBookedToday, senderID, campaignID, a.CampaignLimit, a.MailboxLimit, a.Day).Scan(&ok)
	if err != nil {
		return err
	}
	if !ok {
		return ErrSenderShareClaimed
	}
	return nil
}

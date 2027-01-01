package repository

import (
	"context"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/models"
)

// Both directions share a lock. A managed probe and a warmup opener cannot both go first.
func lockConversation(ctx context.Context, tx pgx.Tx, a, b uuid.UUID) error {
	_, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended(LEAST($1::text,$2::text)||GREATEST($1::text,$2::text), 274))`, a.String(), b.String())
	return err
}

// firstConversationSQL looks up this pair only. A token can predate dispatch, and a receipt can outlive its token.
func firstConversationSQL(a, b, task, before string) string {
	const direction = `
 NOT EXISTS (
   SELECT 1 FROM warmup_tokens prev JOIN tasks prior ON prior.id=prev.task_id
   WHERE prev.sender_account_id=%[1]s AND prev.recipient_account_id=%[2]s
     AND prev.task_id IS DISTINCT FROM %[3]s
     AND (prev.sent_message_id<>'' OR prev.consumed_at IS NOT NULL OR
          (prior.send_executor_started_at IS NOT NULL AND prior.send_result_state IS DISTINCT FROM 'failed'))
     AND COALESCE(prior.send_executor_started_at,prior.completed_at,prev.created_at) <= %[4]s
 ) AND NOT EXISTS (
   SELECT 1 FROM warmup_received earlier
   WHERE earlier.sender_account_id=%[1]s AND earlier.email_account_id=%[2]s
     AND (earlier.task_id IS NULL OR earlier.task_id IS DISTINCT FROM %[3]s)
     AND earlier.created_at <= %[4]s
 ) AND NOT EXISTS (
   SELECT 1 FROM managed_placement_assignments past
   WHERE past.sender_account_id=%[1]s AND past.recipient_account_id=%[2]s
     AND past.started_at <= %[4]s
 )`
	return fmt.Sprintf(direction, a, b, task, before) + " AND " + fmt.Sprintf(direction, b, a, task, before)
}

var stampFirstConversationSQL = `UPDATE warmup_tokens SET first_conversation=(` +
	firstConversationSQL("$2", "$3", "$1", "'infinity'::timestamptz") + `)
 WHERE task_id=$1 AND sender_account_id=$2 AND recipient_account_id=$3 AND first_conversation IS NULL`

func stampFirstConversation(ctx context.Context, tx pgx.Tx, task, sender uuid.UUID) error {
	var recipient uuid.UUID
	var opener bool
	err := tx.QueryRow(ctx, `SELECT wt.recipient_account_id,wt.conversation_turn=0 AND w.parent_task_id IS NULL
 FROM warmup_tokens wt JOIN warmup_tasks w ON w.task_id=wt.task_id
 WHERE wt.task_id=$1 AND wt.sender_account_id=$2`, task, sender).Scan(&recipient, &opener)
	if err != nil {
		return err
	}
	if err = lockConversation(ctx, tx, sender, recipient); err != nil || !opener {
		return err
	}
	_, err = tx.Exec(ctx, stampFirstConversationSQL, task, sender, recipient)
	return err
}

// Older submissions have no snapshot. Compare only earlier attempts, independent of the report dates.
var firstConversationReportSQL = `
 SELECT COALESCE(wr.placement_group,` + recipientGroupSQL("rec") + `) AS provider_group,
   COUNT(*),
   COUNT(*) FILTER (WHERE wr.first_landing='inbox'),
   COUNT(*) FILTER (WHERE wr.first_landing='tabs'),
   COUNT(*) FILTER (WHERE wr.first_landing='spam'),
   COUNT(*) FILTER (WHERE wr.task_id IS NOT NULL AND COALESCE(wr.first_landing,'unknown') NOT IN ('inbox','tabs','spam')),
   COUNT(*) FILTER (WHERE wr.task_id IS NULL)
 FROM email_accounts sender
 JOIN warmup_tokens wt ON wt.sender_account_id=sender.id
 JOIN tasks t ON t.id=wt.task_id AND t.email_account_id=sender.id
 JOIN warmup_tasks w ON w.task_id=t.id
 JOIN email_accounts rec ON rec.id=wt.recipient_account_id
 LEFT JOIN LATERAL (
    SELECT r.task_id,r.placement_group,r.first_landing FROM warmup_received r
    WHERE r.task_id=wt.task_id AND r.email_account_id=rec.id AND r.sender_account_id=sender.id
    ORDER BY r.created_at,r.internal_id LIMIT 1
 ) wr ON true
 WHERE sender.organization_id=$1 AND ($2::uuid IS NULL OR sender.id=$2)
   AND wt.created_at >= $3 AND wt.created_at < $4
   AND wt.conversation_turn=0 AND w.parent_task_id IS NULL AND w.lineage_version=1
   AND wt.sent_message_id<>'' AND t.status='completed' AND t.send_executor_started_at IS NOT NULL
   AND t.send_released_at IS NULL AND t.send_result_state IS DISTINCT FROM 'failed'
   AND rec.organization_id<>sender.organization_id
   AND lower(split_part(rec.email,'@',2))<>lower(split_part(sender.email,'@',2))
   AND ` + trustedReporterSQL("rec.id") + `
   AND COALESCE(wt.first_conversation,(` + firstConversationSQL("wt.sender_account_id", "wt.recipient_account_id", "wt.task_id", "t.send_executor_started_at") + `))
 GROUP BY 1 ORDER BY 1`

func (r *warmupPlacementRepository) FirstConversations(ctx context.Context, orgID uuid.UUID, senderID *uuid.UUID, from, to time.Time) ([]models.FirstConversationPlacement, error) {
	rows, err := r.db.Query(ctx, firstConversationReportSQL, orgID, senderID, from, to.AddDate(0, 0, 1))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []models.FirstConversationPlacement{}
	for rows.Next() {
		var p models.FirstConversationPlacement
		if err := rows.Scan(&p.Group, &p.Sent, &p.Inbox, &p.Tabs, &p.Spam, &p.Other, &p.Unobserved); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

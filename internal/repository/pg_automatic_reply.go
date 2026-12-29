package repository

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/warmbly/warmbly/internal/models"
)

type AutomaticReplies struct{ DB *pgxpool.Pool }

func (r AutomaticReplies) Due(ctx context.Context) ([]models.AIThreadDraft, error) {
	rows, err := r.DB.Query(ctx, `SELECT `+aiDraftCols+` FROM ai_thread_drafts
        WHERE status='pending' AND automatic_reply<>'' AND created_at <= now() - interval '30 seconds'
        ORDER BY created_at,id LIMIT 25`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var drafts []models.AIThreadDraft
	for rows.Next() {
		var d models.AIThreadDraft
		if err := scanAIDraft(rows, &d); err != nil {
			return nil, err
		}
		drafts = append(drafts, d)
	}
	return drafts, rows.Err()
}

func (r AutomaticReplies) Review(ctx context.Context, d models.AIThreadDraft) (bool, error) {
	result, err := r.DB.Exec(ctx, `UPDATE ai_thread_drafts SET automatic_reply='', updated_at=now()
        WHERE organization_id=$1 AND id=$2 AND status='pending' AND automatic_reply<>''`, d.OrganizationID, d.ID)
	return result.RowsAffected() > 0, err
}

type AutomaticReplyClaim struct {
	OrganizationID, DraftID, ActorID uuid.UUID
	Revision                         int64
	Rules                            models.InboxReplyRules
	Verdict                          *InboxTagResult
}

// Claim the exact reviewed copy and persist the send task in the same transaction.
func claimAutomaticReply(ctx context.Context, tx pgx.Tx, task *Task, mail *EmailTask) error {
	c := mail.AutomaticReply
	tag := c.Verdict
	if len(mail.To) != 1 || mail.ThreadID == nil || len(mail.InReplyTo) != 1 || len(mail.CC)+len(mail.BCC) != 0 || tag == nil {
		return ErrDraftOutdated
	}
	if err := lockUniboxThreads(ctx, tx, `SELECT $1::uuid, $2::text UNION ALL
        SELECT $1::uuid, 'automatic:' || lower($3::text) UNION ALL
        SELECT $1::uuid, 'message:' || $4::text`, c.OrganizationID, *mail.ThreadID, mail.To[0], mail.InReplyTo[0]); err != nil {
		return err
	}

	res, err := tx.Exec(ctx, `
        UPDATE ai_thread_drafts d SET status='approved',updated_at=now()
        FROM organizations o, unibox_emails m, inbox_tag_results t, agent_autonomy a
        WHERE d.organization_id=$1 AND d.id=$2 AND d.status='pending' AND d.automatic_reply<>''
          AND d.updated_at=d.created_at AND d.created_at>now()-interval '5 minutes'
          AND d.email_account_id=$3 AND d.thread_id=$4 AND d.to_addr=$5 AND d.in_reply_to=$6
          AND d.body=$7 AND d.subject=$8 AND d.source_message_id=m.id
          AND o.id=$1 AND o.deletion_scheduled_for IS NULL AND o.inbox_agent_enabled AND o.inbox_reply_authorized_by=$9
          AND o.inbox_reply_rules=$10::jsonb AND (o.inbox_agent_all_replies OR d.campaign_id IS NOT NULL)
          AND a.org_id=$1 AND a.revision=$11 AND m.internal_date >= greatest(a.updated_at, o.updated_at)
          AND EXISTS (SELECT 1 FROM organization_members om WHERE om.organization_id=$1
            AND om.user_id=$9 AND om.accepted_at IS NOT NULL AND om.access_scope='workspace'
            AND (om.role='owner' OR (om.permissions & $18::smallint)=$18))
          AND EXISTS (SELECT 1 FROM email_accounts sender WHERE sender.id=$3 AND sender.organization_id=$1 AND sender.status='active')
          AND (d.campaign_id IS NULL OR EXISTS (
            SELECT 1 FROM campaign_leads cl JOIN campaigns camp ON camp.id=cl.campaign_id
            WHERE camp.organization_id=$1 AND cl.campaign_id=d.campaign_id AND cl.contact_id=d.contact_id
              AND camp.status IN ('active','completed') AND NOT (`+liveHold("cl")+`)))
          AND NOT EXISTS (SELECT 1 FROM suppressed_recipients sr WHERE sr.organization_id=$1
            AND (sr.expires_at IS NULL OR sr.expires_at>now())
            AND ((sr.kind='email' AND sr.email=lower(d.to_addr))
              OR (sr.kind='domain' AND sr.email=split_part(lower(d.to_addr),'@',2))))
          AND NOT EXISTS (SELECT 1 FROM partner_organizations WHERE organization_id=$1 AND (state<>'active' OR mode='test'))
          AND m.message_id=$6 AND m.internal_date BETWEEN now()-interval '30 minutes' AND now()+interval '5 minutes'
          AND t.organization_id=$1 AND t.message_id=m.message_id AND t.thread_id=d.thread_id AND t.email_account_id=m.email_id
          AND t.status='complete' AND t.draft_skip_reason IS NULL AND NOT t.needs_review
          AND t.id=$12 AND t.intent=$13 AND t.kind=$14 AND t.answers=$15::jsonb
          AND t.intent_confidence=$16 AND t.kind_confidence=$17
          AND NOT (coalesce(t.actions, ARRAY[]::text[]) && ARRAY['hold','stop','suppress'])
          AND EXISTS (SELECT 1 FROM contacts WHERE id=d.contact_id AND organization_id=$1
            AND lower(email)=lower(d.to_addr) AND subscribed AND verification_status<>'invalid')
          AND NOT EXISTS (SELECT 1 FROM ai_thread_drafts prev WHERE prev.organization_id=$1
            AND prev.status='approved' AND prev.automatic_reply<>'' AND lower(prev.to_addr)=lower(d.to_addr)
            AND prev.created_at>=now()-interval '24 hours'
            AND (prev.automatic_reply=d.automatic_reply OR prev.in_reply_to=d.in_reply_to))
          AND `+currentDraftSource("$1", "d.thread_id", "d.source_message_id"),
		c.OrganizationID, c.DraftID, task.EmailAccountID, *mail.ThreadID, mail.To[0], mail.InReplyTo[0],
		mail.BodyPlain, mail.Subject, c.ActorID, c.Rules, c.Revision, tag.ID, tag.Intent, tag.Kind, tag.Answers, tag.IntentConfidence, tag.KindConfidence,
		models.PermManageSettings|models.PermAccessUnibox|models.PermUseAI)
	if err != nil {
		return err
	}
	if res.RowsAffected() != 1 {
		return ErrDraftOutdated
	}
	return nil
}

// Advance the newest open deal only if it still sits before the selected stage.
func (r AutomaticReplies) AdvanceDeal(ctx context.Context, d models.AIThreadDraft, c *AutomaticReplyClaim) (*uuid.UUID, error) {
	var id uuid.UUID
	err := r.DB.QueryRow(ctx, `
        WITH latest AS (
            SELECT id, stage_id FROM deals
            WHERE organization_id=$1 AND contact_id=$2 AND pipeline_id=$3 AND status='open'
            ORDER BY created_at DESC,id DESC LIMIT 1
        ), moved AS (
            UPDATE deals d SET stage_id=target.id,updated_at=now()
            FROM latest l, pipeline_stages prior, pipeline_stages target, pipelines p
            WHERE d.id=l.id AND d.organization_id=$1 AND d.contact_id=$2 AND d.pipeline_id=$3
              AND d.status='open' AND d.stage_id=l.stage_id AND prior.id=l.stage_id AND target.id=$4
              AND p.id=$3 AND p.organization_id=$1 AND prior.pipeline_id=p.id AND target.pipeline_id=p.id
              AND prior.position<target.position
              AND EXISTS(SELECT 1 FROM organization_members om WHERE om.organization_id=$1 AND om.user_id=$5
                AND om.accepted_at IS NOT NULL AND om.access_scope='workspace' AND (om.role='owner' OR (om.permissions & $9::smallint)=$9))
              AND EXISTS(SELECT 1 FROM agent_autonomy a JOIN organizations o ON o.id=a.org_id
                WHERE o.id=$1 AND a.revision=$7 AND o.inbox_reply_authorized_by=$5 AND o.inbox_reply_rules=$8::jsonb)
            RETURNING d.id,prior.id AS old_stage,target.id AS new_stage
        )
        INSERT INTO contact_activities(contact_id,organization_id,user_id,activity_type,metadata)
        SELECT $2,$1,$5,$6,jsonb_build_object('deal_id',id,'from_stage_id',old_stage,'to_stage_id',new_stage,'source','inbox_agent')
        FROM moved RETURNING (metadata->>'deal_id')::uuid`,
		d.OrganizationID, d.ContactID, c.Rules.PipelineID, c.Rules.StageID, c.ActorID, models.ActivityDealStageChange, c.Revision, c.Rules,
		models.PermManageSettings|models.PermAccessUnibox|models.PermUseAI|models.PermViewContacts|models.PermManageContacts).Scan(&id)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &id, nil
}

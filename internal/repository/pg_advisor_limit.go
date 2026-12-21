package repository

import (
	"context"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

type AdvisorLimit struct {
	Org, Actor     uuid.UUID
	Revision       int64
	SettingsAt     time.Time
	Mailbox        AdvisorMailbox
	Next           *int
	Reason, Action string
}

// Persist a change and its receipt together. A concurrent evaluation, member
// change, owner hold or policy update invalidates the snapshot.
func (r *advisorRepository) SetAdvisorLimit(ctx context.Context, change AdvisorLimit) (bool, error) {
	m := change.Mailbox
	result, err := r.db.Exec(ctx, `
		WITH changed AS (
			UPDATE email_accounts e SET advisor_cold_cap=$4,
			      advisor_cold_reason=CASE WHEN $4::integer IS NULL THEN NULL ELSE $5 END,
			      advisor_cold_since=CASE WHEN $4::integer IS NULL THEN NULL ELSE NOW() END
			FROM advisor_settings s, agent_autonomy a, organization_members member
			WHERE e.organization_id=$1 AND e.id=$2 AND e.status='active' AND e.seed_scope IS NULL
			  AND e.send_lifecycle='active' AND e.campaign_limit=$6
			  AND e.advisor_cold_cap IS NOT DISTINCT FROM $7::integer
			  AND e.advisor_cold_since IS NOT DISTINCT FROM $8::timestamptz
			  AND e.send_lifecycle_since IS NOT DISTINCT FROM $13::timestamptz
			  AND s.organization_id=$1 AND s.enabled AND s.autopilot AND s.autopilot_actor_id=$3 AND s.updated_at=$9
			  AND a.org_id=$1 AND a.revision=$10
			  AND member.organization_id=$1 AND member.user_id=$3 AND member.accepted_at IS NOT NULL
			  AND member.access_scope='workspace' AND (member.role='owner' OR (member.permissions & $11::smallint)=$11)
			  AND NOT EXISTS (SELECT 1 FROM partner_organizations WHERE organization_id=$1 AND state<>'active')
			  AND NOT EXISTS (SELECT 1 FROM organizations WHERE id=$1 AND deletion_scheduled_for IS NOT NULL)
			RETURNING e.id
		)
		INSERT INTO agent_operations(org_id, actor_id, agent, tool, request_key, fingerprint, state, finished_at)
		SELECT $1, $3, 'advisor', $12, gen_random_uuid(), uuid_send(id), 'completed', NOW() FROM changed`,
		change.Org, m.ID, change.Actor, change.Next, change.Reason, m.CampaignLimit, m.AdvisorCap,
		m.AdvisorSince, change.SettingsAt, change.Revision, models.PermManageSettings|models.PermManageEmails,
		change.Action, m.LifecycleSince)
	return result.RowsAffected() == 1, err
}

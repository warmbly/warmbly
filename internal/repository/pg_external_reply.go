package repository

import (
	"context"
	"errors"

	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/models"
)

var ErrExternalReplyScope = errors.New("this reply affects other campaigns")

func (r *campaignProgressRepository) ChangeExternalReplies(ctx context.Context, change models.ExternalReplyChange) (int, []string, error) {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return 0, nil, err
	}
	defer tx.Rollback(ctx)

	// A batch must belong to this campaign in full. Lock overlapping stops in the same order.
	org, campaign, contacts := change.OrganizationID, change.CampaignID, change.ContactIDs
	var found int
	err = tx.QueryRow(ctx, `
		SELECT count(*) FILTER (WHERE campaign_id = $2) FROM (
			SELECT cl.campaign_id FROM campaign_leads cl
			JOIN campaigns cam ON cam.id = cl.campaign_id AND cam.organization_id = $1
			JOIN contacts c ON c.id = cl.contact_id AND c.organization_id = $1
			WHERE cl.contact_id = ANY($3::uuid[]) AND (cl.campaign_id = $2
				OR ($4 AND cam.status = 'active') OR (NOT $6 AND $5 = ANY(cl.external_reply_stops)))
			ORDER BY cl.contact_id, cl.campaign_id FOR UPDATE OF cl
		) locked`, org, campaign, contacts, change.Input.StopScope == "all_active", change.UndoID, change.Restricted).Scan(&found)
	if err != nil {
		return 0, nil, err
	}
	if found != len(contacts) || found == 0 {
		return 0, nil, ErrLeadNotInCampaign
	}
	var actor string
	err = tx.QueryRow(ctx, `
		SELECT COALESCE(NULLIF(btrim(first_name || ' ' || last_name), ''), id::text)
		FROM users WHERE id = $1`, change.UserID).Scan(&actor)
	if err != nil {
		return 0, nil, err
	}

	if change.UndoID != nil {
		var scope string
		err = tx.QueryRow(ctx, `
			UPDATE campaign_external_replies
			SET undo_id = gen_random_uuid(), undone_at = clock_timestamp(), undone_by = $5, undone_user_id = $6
			WHERE organization_id = $1 AND campaign_id = $2 AND contact_id = $3 AND id = $4 AND undone_at IS NULL
			RETURNING stop_scope`, org, campaign, contacts[0], change.UndoID, actor, change.UserID).Scan(&scope)
		if errors.Is(err, pgx.ErrNoRows) {
			return 0, nil, nil
		}
		if err != nil {
			return 0, nil, err
		}
		if change.Restricted && scope == "all_active" {
			return 0, nil, ErrExternalReplyScope
		}
		rows, err := tx.Query(ctx, `
			UPDATE campaign_leads cl
			SET external_reply_stops = NULLIF(array_remove(cl.external_reply_stops, $4::uuid), '{}'::uuid[])
			FROM campaigns cam
			WHERE cam.organization_id = $1 AND cam.id = cl.campaign_id AND cl.contact_id = $3
			  AND (cl.campaign_id = $2 OR $5) AND $4 = ANY(cl.external_reply_stops)
			RETURNING cl.campaign_id::text`, org, campaign, contacts[0], change.UndoID, scope == "all_active")
		if err != nil {
			return 0, nil, err
		}
		wake, err := pgx.CollectRows(rows, pgx.RowTo[string])
		if err != nil {
			return 0, nil, err
		}
		return 1, wake, tx.Commit(ctx)
	}

	// Credit only the originating campaign. A retry leaves existing replies and their holds alone.
	var changed int
	err = tx.QueryRow(ctx, `
		WITH recorded AS (
			INSERT INTO campaign_external_replies
				(organization_id, campaign_id, contact_id, source, note, stop_scope, recorded_by, recorded_user_id)
			SELECT $1, $2, contact_id, $4, $5, $6, $7, $8 FROM unnest($3::uuid[]) AS ids(contact_id)
			ON CONFLICT (campaign_id, contact_id) WHERE undone_at IS NULL DO NOTHING
			RETURNING id, contact_id, campaign_id, organization_id, stop_scope
		), stopped AS (
			UPDATE campaign_leads cl SET external_reply_stops = array_append(cl.external_reply_stops, r.id)
			FROM recorded r JOIN campaigns cam ON cam.organization_id = r.organization_id
			WHERE cl.contact_id = r.contact_id AND cl.campaign_id = cam.id AND r.stop_scope <> 'none'
			  AND (cam.id = r.campaign_id OR (r.stop_scope = 'all_active' AND cam.status = 'active'))
		)
		SELECT count(*) FROM recorded`, org, campaign, contacts, change.Input.Source, change.Input.Note,
		change.Input.StopScope, actor, change.UserID).Scan(&changed)
	if err != nil {
		return 0, nil, err
	}
	return changed, nil, tx.Commit(ctx)
}

func externalReplyJSON(alias string) string {
	return `(SELECT json_build_object('id', er.id, 'source', er.source, 'note', er.note, 'stop_scope', er.stop_scope,
		'recorded_by', er.recorded_by, 'recorded_at', er.recorded_at)
		FROM campaign_external_replies er
		WHERE er.campaign_id = ` + alias + `.campaign_id AND er.contact_id = ` + alias + `.contact_id
		  AND er.organization_id = c.organization_id AND er.undone_at IS NULL)`
}

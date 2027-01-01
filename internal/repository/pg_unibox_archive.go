package repository

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/warmbly/warmbly/internal/models"
)

type ArchiveJob struct {
	models.UniboxThreadRef
	ID             uuid.UUID
	ArchivedAt     time.Time
	AutomationID   *uuid.UUID
	SubscriptionID *uuid.UUID
	Started        bool
	Outcome        *ArchiveOutcome
	admitted       bool
	queue          *ArchiveQueue
	leaseUntil     time.Time
}

// Store only the fields needed to finish run history.
type ArchiveOutcome struct {
	Status  string                        `json:"status"`
	Detail  string                        `json:"detail,omitempty"`
	Records int                           `json:"records,omitempty"`
	Nodes   []models.AutomationNodeResult `json:"nodes,omitempty"`
}

type ArchiveQueue struct{ db *pgxpool.Pool }

func NewArchiveQueue(db *pgxpool.Pool) *ArchiveQueue { return &ArchiveQueue{db: db} }

// A lease recovers interrupted work without holding a connection across provider calls.
func (q *ArchiveQueue) claim(ctx context.Context) (ArchiveJob, error) {
	job := ArchiveJob{queue: q}
	err := q.db.QueryRow(ctx, `
		WITH due AS (
			SELECT id FROM unibox_archive_queue WHERE available_at <= NOW()
			ORDER BY available_at, id LIMIT 1 FOR UPDATE SKIP LOCKED
		)
		UPDATE unibox_archive_queue q SET available_at = NOW() + INTERVAL '1 minute'
		FROM due WHERE q.id = due.id
		RETURNING q.id, q.organization_id, q.email_account_id, q.thread_id, q.archived_at,
		          q.automation_id, q.subscription_id, q.available_at, q.admitted,
		          q.started_at IS NOT NULL, q.outcome`).
		Scan(&job.ID, &job.OrganizationID, &job.EmailAccountID, &job.ThreadID,
			&job.ArchivedAt, &job.AutomationID, &job.SubscriptionID, &job.leaseUntil,
			&job.admitted, &job.Started, &job.Outcome)
	return job, err
}

const ackArchive = `DELETE FROM unibox_archive_queue WHERE id = $1 AND available_at = $2`

func (q *ArchiveQueue) Drain(ctx context.Context, admit func(context.Context, models.UniboxThreadRef) bool, run func(context.Context, ArchiveJob) error) error {
	var failures error
	for range 100 {
		job, err := q.claim(ctx)
		if errors.Is(err, pgx.ErrNoRows) {
			break
		}
		if err != nil {
			return errors.Join(failures, err)
		}
		if job.AutomationID != nil || job.SubscriptionID != nil {
			actionCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
			err = run(actionCtx, job)
			cancel()
		} else if job.admitted || admit(ctx, job.UniboxThreadRef) {
			if !job.admitted {
				// Fan-out can roll back. An admitted event keeps its place in the rate window.
				save, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
				_, err = q.db.Exec(save, `UPDATE unibox_archive_queue SET admitted = true
					WHERE id = $1 AND available_at = $2`, job.ID, job.leaseUntil)
				cancel()
			}
			if err == nil {
				err = q.enqueueArchiveDeliveries(ctx, job, models.WebhookEventThreadArchived)
			}
		} else {
			err = job.Skip(ctx)
		}
		if err != nil {
			failures = errors.Join(failures, fmt.Errorf("archive job %s: %w", job.ID, err))
		}
	}
	return failures
}

// Skip drops a throttled event or a target that no longer matches, before execution.
func (j ArchiveJob) Skip(ctx context.Context) error {
	_, err := j.queue.db.Exec(ctx, ackArchive+" AND started_at IS NULL", j.ID, j.leaseUntil)
	return err
}

// Commit the execution boundary with the run. A prepared history row alone is safe to resume.
func (j ArchiveJob) Start(ctx context.Context, syncRun *models.IntegrationSyncRun) (bool, error) {
	const claim = `WITH claimed AS (
		UPDATE unibox_archive_queue SET started_at = statement_timestamp()
		WHERE id = $1 AND available_at = $2 AND started_at IS NULL
		RETURNING id, organization_id, automation_id, started_at
	) `
	if j.AutomationID != nil {
		return j.writeRun(ctx, claim+`
			INSERT INTO automation_runs (id, automation_id, organization_id, trigger_event, started_at)
			SELECT id, automation_id, organization_id, $3, started_at FROM claimed
			ON CONFLICT (id) DO UPDATE SET started_at = EXCLUDED.started_at
			WHERE automation_runs.status = 'running' AND automation_runs.automation_id = EXCLUDED.automation_id
			  AND automation_runs.organization_id = EXCLUDED.organization_id`, j.ID, j.leaseUntil, models.WebhookEventThreadArchived)
	}
	if syncRun == nil || j.SubscriptionID == nil {
		return false, errors.New("archive action has no target")
	}
	return j.writeRun(ctx, claim+`
		INSERT INTO integration_sync_runs (id, connection_id, organization_id, kind, detail, started_at)
		SELECT id, $3, organization_id, $4, $5, started_at FROM claimed
		ON CONFLICT (id) DO UPDATE SET started_at = EXCLUDED.started_at
		WHERE integration_sync_runs.status = 'running' AND integration_sync_runs.connection_id = EXCLUDED.connection_id
		  AND integration_sync_runs.organization_id = EXCLUDED.organization_id`,
		j.ID, j.leaseUntil, syncRun.ConnectionID, syncRun.Kind, syncRun.Detail)
}

func (j ArchiveJob) writeRun(ctx context.Context, query string, args ...any) (bool, error) {
	tag, err := j.queue.db.Exec(ctx, query, args...)
	if err != nil || tag.RowsAffected() == 1 {
		return err == nil, err
	}
	// A terminal run needs no new action or announcement.
	_, err = j.queue.db.Exec(ctx, ackArchive+`
		AND (EXISTS (SELECT 1 FROM automation_runs r WHERE r.id = $1 AND r.organization_id = $3
			AND r.automation_id = unibox_archive_queue.automation_id AND r.status IN ('success','error'))
		OR (subscription_id IS NOT NULL AND EXISTS (SELECT 1 FROM integration_sync_runs r
			WHERE r.id = $1 AND r.organization_id = $3 AND r.status IN ('success','error'))))`,
		j.ID, j.leaseUntil, j.OrganizationID)
	return false, err
}

// Save the provider result before attempting the history write. A retry only finalizes.
func (j ArchiveJob) Finish(ctx context.Context, outcome ArchiveOutcome) (bool, error) {
	if j.Outcome == nil {
		tag, err := j.queue.db.Exec(ctx, `
			UPDATE unibox_archive_queue SET outcome = $3
			WHERE id = $1 AND available_at = $2 AND started_at IS NOT NULL AND outcome IS NULL`,
			j.ID, j.leaseUntil, outcome)
		if err != nil || tag.RowsAffected() == 0 {
			return false, err
		}
	}
	// Only acknowledge a saved history row, under the same lease.
	const pending = `WITH pending AS (
		SELECT id, organization_id, outcome FROM unibox_archive_queue
		WHERE id = $1 AND available_at = $2 AND outcome IS NOT NULL FOR UPDATE
	), saved AS (`
	const acknowledge = ` RETURNING r.id)
		DELETE FROM unibox_archive_queue q USING saved WHERE q.id = saved.id`
	if j.AutomationID != nil {
		return j.writeRun(ctx, pending+`
			UPDATE automation_runs r SET status = d.outcome->>'status',
				error_detail = COALESCE(d.outcome->>'detail', ''),
				node_results = COALESCE(d.outcome->'nodes', '[]'::jsonb), finished_at = NOW()
			FROM pending d WHERE r.id = d.id AND r.organization_id = d.organization_id AND r.status = 'running'`+acknowledge, j.ID, j.leaseUntil)
	}
	return j.writeRun(ctx, pending+`
		UPDATE integration_sync_runs r SET status = d.outcome->>'status',
			detail = COALESCE(d.outcome->>'detail', ''),
			records_processed = COALESCE((d.outcome->>'records')::integer, 0), finished_at = NOW()
		FROM pending d WHERE r.id = d.id AND r.organization_id = d.organization_id AND r.status = 'running'`+acknowledge, j.ID, j.leaseUntil)
}

// A failed fan-out leaves the original event intact and no partial deliveries.
func (q *ArchiveQueue) enqueueArchiveDeliveries(ctx context.Context, job ArchiveJob, event models.WebhookEventType) error {
	payload, err := json.Marshal(models.WebhookPayload{
		ID: job.ID, EventType: event, OrganizationID: job.OrganizationID,
		CreatedAt: job.ArchivedAt.UTC(), Data: job.ArchiveEventData(),
	})
	if err != nil {
		return err
	}
	return pgx.BeginFunc(ctx, q.db, func(tx pgx.Tx) error {
		owned, err := tx.Exec(ctx, ackArchive, job.ID, job.leaseUntil)
		if err != nil || owned.RowsAffected() == 0 {
			return err
		}
		deliveries, err := tx.Exec(ctx, `
			INSERT INTO webhook_deliveries (endpoint_id, organization_id, event_type, event_id, payload)
			SELECT id, organization_id, $2, $4, $5::jsonb `+matchingWebhookEndpointsSQL+`
			  AND verified_at <= $6 AND created_at <= $6`,
			job.OrganizationID, string(event), models.IsFirehoseEvent(event), job.ID, payload, job.ArchivedAt)
		if err != nil {
			return err
		}
		_, err = tx.Exec(ctx, `
			INSERT INTO unibox_archive_queue (organization_id, email_account_id, thread_id, archived_at, automation_id, subscription_id)
			SELECT $1::uuid, $3::uuid, $4::text, $5::timestamptz, id, NULL::uuid `+matchingAutomationsSQL+`
			  AND created_at <= $5
			UNION ALL
			SELECT $1, $3, $4, $5, NULL::uuid, s.id `+matchingSubscriptionsSQL+`
			  AND s.created_at <= $5`, job.OrganizationID, string(event), job.EmailAccountID, job.ThreadID, job.ArchivedAt)
		if err != nil {
			return err
		}
		if deliveries.RowsAffected() > 0 && deliveryNotifyDue() {
			_, err = tx.Exec(ctx, "SELECT pg_notify('"+WebhookDeliveryChannel+"', '')")
		}
		return err
	})
}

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
	leaseUntil     time.Time
}

type ArchiveQueue struct{ db *pgxpool.Pool }

func NewArchiveQueue(db *pgxpool.Pool) *ArchiveQueue { return &ArchiveQueue{db: db} }

// A lease recovers interrupted work without holding a connection across provider calls.
func (q *ArchiveQueue) claim(ctx context.Context) (ArchiveJob, error) {
	var job ArchiveJob
	err := q.db.QueryRow(ctx, `
		WITH due AS (
			SELECT id FROM unibox_archive_queue WHERE available_at <= NOW()
			ORDER BY available_at, id LIMIT 1 FOR UPDATE SKIP LOCKED
		)
		UPDATE unibox_archive_queue q SET available_at = NOW() + INTERVAL '1 minute'
		FROM due WHERE q.id = due.id
		RETURNING q.id, q.organization_id, q.email_account_id, q.thread_id, q.archived_at,
		          q.automation_id, q.subscription_id, q.available_at`).
		Scan(&job.ID, &job.OrganizationID, &job.EmailAccountID, &job.ThreadID,
			&job.ArchivedAt, &job.AutomationID, &job.SubscriptionID, &job.leaseUntil)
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
			if err == nil {
				_, err = q.db.Exec(ctx, ackArchive, job.ID, job.leaseUntil)
			}
		} else if admit(ctx, job.UniboxThreadRef) {
			err = q.enqueueArchiveDeliveries(ctx, job, models.WebhookEventThreadArchived)
		} else {
			_, err = q.db.Exec(ctx, ackArchive, job.ID, job.leaseUntil)
		}
		if err != nil {
			failures = errors.Join(failures, fmt.Errorf("archive job %s: %w", job.ID, err))
		}
	}
	return failures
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

package repository

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
)

const mailboxBodyBackfillKey = "unibox.mailbox_body_backfill"

func (r *MessageBodyRepository) BeginMailboxBodyBackfill(ctx context.Context) (UniboxBodyBackfill, error) {
	var progress UniboxBodyBackfill
	_, err := r.db.Exec(ctx, "INSERT INTO admin_settings(key) VALUES ($1) ON CONFLICT DO NOTHING", mailboxBodyBackfillKey)
	if err != nil {
		return progress, err
	}
	// Take the cutoff after committing the marker that queues subsequent blob arrivals.
	var cutoff string
	err = r.db.QueryRow(ctx, `SELECT value,pg_snapshot_xmax(pg_current_snapshot())::text
		FROM admin_settings WHERE key=$1`, mailboxBodyBackfillKey).Scan(&progress, &cutoff)
	if err != nil || progress.Done || progress.After != uuid.Nil {
		return progress, err
	}
	// Let inserts that missed the marker commit before paging, without locking the inbox.
	for {
		var ready bool
		err = r.db.QueryRow(ctx, "SELECT pg_snapshot_xmin(pg_current_snapshot()) >= $1::text::xid8", cutoff).Scan(&ready)
		if err != nil || ready {
			return progress, err
		}
		select {
		case <-ctx.Done():
			return progress, ctx.Err()
		case <-time.After(time.Second):
		}
	}
}

// A page includes skipped rows so even a fully migrated inbox takes bounded queries.
type MailboxBodyTarget struct {
	UniboxBodyTarget
	Skip bool
}

func (r *MessageBodyRepository) MailboxBodyPage(ctx context.Context, after uuid.UUID, limit int) ([]MailboxBodyTarget, error) {
	rows, err := r.db.Query(ctx, `WITH page AS MATERIALIZED (
		SELECT id,user_id,email_id FROM unibox_emails WHERE id>$1 ORDER BY id LIMIT $2
	)
	SELECT a.organization_id,p.id,p.user_id,p.email_id,b.id IS NOT NULL OR q.id IS NOT NULL
	FROM page p JOIN email_accounts a ON a.id=p.email_id
	LEFT JOIN mailbox_message_bodies b ON b.email_id=p.email_id AND b.id=p.id
	LEFT JOIN mailbox_body_backfill q ON q.id=p.id
	ORDER BY p.id`, after, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[MailboxBodyTarget])
}

func (r *MessageBodyRepository) SaveMailboxBodyBackfill(ctx context.Context, progress UniboxBodyBackfill) error {
	_, err := r.db.Exec(ctx, `UPDATE admin_settings SET value=$2,updated_at=now() WHERE key=$1`, mailboxBodyBackfillKey, progress)
	return err
}

func (r *MessageBodyRepository) DueMailboxBodies(ctx context.Context, limit int) ([]MailboxBodyTarget, error) {
	// A workspace import can supply its own original after inserting the inbox row.
	rows, err := r.db.Query(ctx, `WITH due AS MATERIALIZED (
		SELECT id FROM mailbox_body_backfill WHERE retry_at<=now() ORDER BY retry_at,id LIMIT $1
	), ready AS MATERIALIZED (
		SELECT a.organization_id,u.id,u.user_id,u.email_id,b.id IS NOT NULL AS stored
		FROM due JOIN unibox_emails u USING(id) JOIN email_accounts a ON a.id=u.email_id
		LEFT JOIN mailbox_message_bodies b ON b.email_id=u.email_id AND b.id=u.id
	), retired AS (
		DELETE FROM mailbox_body_backfill q USING ready r WHERE q.id=r.id AND r.stored
	) SELECT organization_id,id,user_id,email_id,stored FROM ready`, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[MailboxBodyTarget])
}

type MailboxBodyFailure string

var ErrMailboxBodyKey = errors.New("mailbox body encryption unavailable")

const (
	MailboxBodyMissing MailboxBodyFailure = "missing"
	MailboxBodyInvalid MailboxBodyFailure = "invalid"
	MailboxBodyRead    MailboxBodyFailure = "read"
	MailboxBodyKey     MailboxBodyFailure = "encryption"
)

func (r *MessageBodyRepository) DeferMailboxBody(ctx context.Context, t UniboxBodyTarget, failure MailboxBodyFailure) error {
	_, err := r.db.Exec(ctx, `INSERT INTO mailbox_body_backfill AS q(id,retry_at,attempts,last_error)
		SELECT u.id,now()+interval '1 minute',1,$5 FROM unibox_emails u
		JOIN email_accounts a ON a.id=u.email_id
		WHERE a.organization_id=$1 AND u.email_id=$2 AND u.user_id=$3 AND u.id=$4
		FOR KEY SHARE OF u
		ON CONFLICT (id) DO UPDATE SET
			attempts=CASE WHEN q.last_error=$5 THEN q.attempts+1 ELSE 1 END,last_error=$5,
			retry_at=now()+CASE
				WHEN q.last_error IS DISTINCT FROM $5 THEN interval '1 minute'
				WHEN $5 IN ('missing','invalid') THEN
					LEAST(interval '30 days',interval '1 minute' * (1 << (3*LEAST(q.attempts,6))))
				ELSE LEAST(interval '1 day',interval '1 minute' * (1 << LEAST(q.attempts,11))) END`,
		t.OrganizationID, t.EmailID, t.UserID, t.ID, failure)
	return err
}

// Recheck ownership after the blob read and serialize the insert with inbox deletion.
func (r *MessageBodyRepository) CopyMailboxBody(ctx context.Context, t UniboxBodyTarget, data []byte) error {
	if r.keys == nil {
		return ErrMailboxBodyKey
	}
	key, err := r.keys.Cipher(ctx, t.OrganizationID)
	if err != nil {
		return ErrMailboxBodyKey
	}
	sealed, err := key.SealBytes(data, emsg.MailboxScope(t.EmailID, t.ID))
	if err != nil {
		return ErrMailboxBodyKey
	}
	_, err = r.db.Exec(ctx, `WITH owned AS (
		SELECT a.organization_id,u.email_id,u.id FROM unibox_emails u
		JOIN email_accounts a ON a.id=u.email_id
		WHERE a.organization_id=$1 AND u.email_id=$2 AND u.user_id=$3 AND u.id=$4
		FOR SHARE OF u,a
	), copied AS (
		INSERT INTO mailbox_message_bodies(organization_id,email_id,id,payload)
		SELECT organization_id,email_id,id,$5 FROM owned ON CONFLICT DO NOTHING
	) DELETE FROM mailbox_body_backfill q USING owned WHERE q.id=owned.id`,
		t.OrganizationID, t.EmailID, t.UserID, t.ID, sealed)
	return err
}

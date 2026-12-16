package repository

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
)

type MessageBodyRepository struct {
	db   *db.DB
	keys cipher.CipherService
}

func NewMessageBodyRepository(d *db.DB, keys cipher.CipherService) *MessageBodyRepository {
	return &MessageBodyRepository{db: d, keys: keys}
}

// StoreDispatch returns an empty key only for a worker on the blob protocol.
func (r *MessageBodyRepository) StoreDispatch(ctx context.Context, org, mailbox, task, worker uuid.UUID, body *emsg.EmailBlob) (string, error) {
	if body == nil || r.keys == nil {
		return "", ErrSendAdmissionDenied
	}
	nonce, err := uuid.Parse(body.DispatchNonce)
	if err != nil || nonce == uuid.Nil {
		return "", ErrSendAdmissionDenied
	}
	plain, err := body.EncodeBinary()
	if err != nil {
		return "", err
	}
	key, err := r.keys.Cipher(ctx, org)
	if err != nil {
		return "", err
	}
	sealed, err := key.SealBytes(plain, emsg.DispatchScope(task, mailbox, worker))
	if err != nil {
		return "", err
	}
	var protocol int
	var saved bool
	err = r.db.QueryRow(ctx, `WITH reservation AS (
		SELECT n.warmup_send_protocol AS protocol FROM tasks t
		JOIN email_accounts a ON a.id=t.email_account_id
		JOIN fleet_nodes n ON n.id=a.worker_id
		WHERE t.id=$1 AND a.id=$2 AND a.organization_id=$3 AND a.worker_id=$4
		  AND t.send_executor_worker=$4 AND t.send_executor_nonce=$5
		  AND t.send_executor_started_at IS NULL AND t.send_released_at IS NULL
		  AND t.send_result_applied_at IS NULL AND t.status='completed'
		  AND t.campaign_send_isolated_at IS NULL AND n.role='worker' AND n.active
		  AND n.warmup_send_protocol>=2 AND n.last_seen_at>now()-interval '10 minutes'
		FOR UPDATE OF t
	), saved AS (
		INSERT INTO outbound_message_bodies(task_id,email_id,organization_id,nonce,payload)
		SELECT $1,$2,$3,$5,$6 FROM reservation WHERE protocol>=3 RETURNING 1
	) SELECT protocol, EXISTS (SELECT 1 FROM saved) FROM reservation`,
		task, mailbox, org, worker, nonce, sealed).Scan(&protocol, &saved)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", ErrSendAdmissionDenied
	}
	if err != nil {
		return "", err
	}
	if protocol < 3 {
		return "", nil
	}
	if !saved {
		return "", ErrSendAdmissionDenied
	}
	return emsg.DispatchKey(sealed), nil
}

// MailboxBody returns nil only when the caller should try a legacy object.
func (r *MessageBodyRepository) MailboxBody(ctx context.Context, org, mailbox, message uuid.UUID) (*emsg.EmailBlob, error) {
	var payload []byte
	err := r.db.QueryRow(ctx, `SELECT b.payload FROM mailbox_message_bodies b
		JOIN email_accounts a ON a.id=b.email_id AND a.organization_id=b.organization_id
		WHERE b.organization_id=$1 AND b.email_id=$2 AND b.id=$3 AND b.unfiled_since IS NULL`,
		org, mailbox, message).Scan(&payload)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if r.keys == nil {
		return nil, errors.New("mailbox body decryption unavailable")
	}
	key, err := r.keys.Cipher(ctx, org)
	if err != nil {
		return nil, err
	}
	plain, err := key.OpenBytes(payload, emsg.MailboxScope(mailbox, message))
	if err != nil {
		return nil, err
	}
	return emsg.DecodeBinary(bytes.NewReader(plain))
}

// DiscardArrivalBody releases an intentionally ignored arrival without removing a visible copy on replay.
func (r *pgEmailMessageMapRepository) DiscardArrivalBody(ctx context.Context, user, mailbox, message uuid.UUID) error {
	_, err := r.db.Exec(ctx, `DELETE FROM mailbox_message_bodies b USING email_accounts a
		WHERE a.user_id=$1 AND a.id=$2 AND b.organization_id=a.organization_id AND b.email_id=a.id AND b.id=$3
		AND b.unfiled_since IS NOT NULL
		AND NOT EXISTS (SELECT 1 FROM unibox_emails u WHERE u.email_id=b.email_id AND u.id=b.id)
		AND NOT EXISTS (SELECT 1 FROM warmup_received wr WHERE wr.email_account_id=b.email_id AND wr.internal_id=b.id)`, user, mailbox, message)
	return err
}

func sentMessageDigest(raw string) []byte {
	id := strings.Trim(strings.TrimSpace(raw), "<>")
	if id == "" {
		return nil
	}
	digest := sha256.Sum256([]byte(id))
	return digest[:]
}

// Sent copies can lose their provider id on a move. Match only a proven send in this mailbox.
func (r *pgEmailMessageMapRepository) RemoveWarmupBody(ctx context.Context, req WarmupBodyRemoval) (bool, error) {
	// Received copies have an exact internal ID. Only a sent copy needs the RFC lookup.
	var sentID string
	if req.InternalID == uuid.Nil {
		sentID = strings.Trim(strings.TrimSpace(req.MessageID), "<>")
	}
	tag, err := r.db.Exec(ctx, `DELETE FROM mailbox_message_bodies b USING email_accounts a
		WHERE a.id=$1 AND a.worker_id=$2 AND b.email_id=a.id AND b.organization_id=a.organization_id
		AND b.unfiled_since IS NOT NULL
		AND ((b.id=$3 AND EXISTS (SELECT 1 FROM warmup_received wr WHERE wr.email_account_id=a.id AND wr.internal_id=b.id))
		 OR (b.sent_digest=$4 AND EXISTS (SELECT 1 FROM warmup_tokens t
			WHERE t.sender_account_id=a.id AND t.sent_message_id<>'' AND btrim(t.sent_message_id,'<>')=$5)))
		AND NOT EXISTS (SELECT 1 FROM unibox_emails u WHERE u.email_id=b.email_id AND u.id=b.id)
		AND NOT EXISTS (SELECT 1 FROM unibox_pending_emails p WHERE p.email_account_id=b.email_id AND p.id=b.id)
		AND NOT EXISTS (SELECT 1 FROM sync_arrival_outbox o WHERE o.user_id=a.user_id AND o.email_id=b.email_id AND o.id=b.id AND o.stage=0)`,
		req.MailboxID, req.WorkerID, req.InternalID, sentMessageDigest(sentID), sentID)
	return tag.RowsAffected() > 0, err
}

// Hidden copies can outlive a provider move, a lost removal command or their delivery evidence.
func (r *warmupRepository) pruneUnfiledBodies(ctx context.Context, mailDays int) (int64, error) {
	return DeleteInBatches(ctx, r.db, "mailbox_message_bodies", `
		SELECT b.ctid FROM email_accounts a
		CROSS JOIN LATERAL (
			SELECT m.ctid FROM mailbox_message_bodies m
			WHERE m.email_id=a.id AND m.organization_id=a.organization_id
				AND m.unfiled_since < now() - make_interval(days => COALESCE(a.warmup_retention_days, $2))
				AND NOT EXISTS (SELECT 1 FROM unibox_emails u WHERE u.email_id=a.id AND u.id=m.id)
				AND NOT EXISTS (SELECT 1 FROM unibox_pending_emails p WHERE p.email_account_id=a.id AND p.id=m.id)
				AND NOT EXISTS (SELECT 1 FROM sync_arrival_outbox o WHERE o.user_id=a.user_id AND o.email_id=a.id AND o.id=m.id AND o.stage=0)
			LIMIT $1
		) b
		LIMIT $1`, mailDays)
}

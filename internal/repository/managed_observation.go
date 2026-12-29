package repository

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
)

// ErrManagedConfirmation defers an early arrival until the provider's final Message-ID is known.
var ErrManagedConfirmation = errors.New("waiting for managed placement confirmation")

// Delivery reports identify a send by its original Message-ID, never by the report's subject.
func (r *placementRepository) IsManagedReport(ctx context.Context, senderID uuid.UUID, originalMessageID string) (bool, error) {
	mid := strings.Trim(strings.TrimSpace(originalMessageID), "<>")
	if config.SelfHosted() || mid == "" {
		return false, nil
	}
	var matched, pending bool
	err := r.db.QueryRow(ctx, `WITH original AS (
 SELECT id,task_type FROM tasks WHERE email_account_id=$1 AND btrim(message_id,'<>')=$2
 )
 SELECT EXISTS (
   SELECT 1 FROM original t JOIN placement_results pr ON pr.task_id=t.id JOIN placement_tests pt ON pt.id=pr.test_id
   WHERE t.task_type='placement' AND pt.sender_account_id=$1 AND pt.panel='managed'
 ), NOT EXISTS (SELECT 1 FROM original) AND EXISTS (
   SELECT 1 FROM managed_placement_assignments m JOIN placement_results pr ON pr.id=m.result_id
   WHERE m.sender_account_id=$1 AND m.started_at>NOW()-INTERVAL '10 minutes'
     AND pr.folder='pending' AND pr.sent_at IS NULL
 )`, senderID, mid).Scan(&matched, &pending)
	if err != nil {
		return false, err
	}
	if pending {
		return false, ErrManagedConfirmation
	}
	return matched, nil
}

// Only a provider-confirmed Message-ID can establish a match. Subject can only delay processing.
const managedArrivalSQL = `SELECT pr.id,pr.sent_at IS NOT NULL
 FROM managed_placement_assignments m JOIN placement_results pr ON pr.id=m.result_id
 JOIN placement_tests pt ON pt.id=pr.test_id AND pt.sender_account_id=m.sender_account_id
 WHERE (($2 AND m.sender_account_id=$1) OR (NOT $2 AND m.recipient_account_id=$1))
 AND m.started_at IS NOT NULL AND pt.panel='managed' AND lower(pt.sender_email)=lower($3)
 AND (NOT $2 OR m.recipient_digest=sha256(convert_to(lower($4::text),'UTF8')))
 AND ((pr.sent_at IS NOT NULL AND btrim(pr.message_id,'<> ')=$5)
   OR (pr.folder='pending' AND pr.sent_at IS NULL AND m.started_at>NOW()-INTERVAL '10 minutes' AND pt.subject=$6))
 ORDER BY pr.sent_at IS NULL LIMIT 1`

const managedReceiptAllowedSQL = `EXISTS (
 SELECT 1 FROM email_accounts ea
 WHERE ea.id=m.recipient_account_id AND ea.organization_id=m.recipient_organization_id
   AND ea.status='active' AND ea.test_mode='diagnostic' AND ea.test_receive_enabled
   AND ea.warmup IS NOT NULL AND ea.warmup_paused_at IS NULL AND ea.warmup_stopped_at IS NULL
   AND m.recipient_digest=sha256(convert_to(lower(ea.email),'UTF8')))`

// RecordPlacementArrival checks both panels in one round trip. Only managed mail bypasses inbox automation.
func (r *placementRepository) RecordPlacementArrival(ctx context.Context, msg *models.EmailMessageStoreData, from, to string, at time.Time) (bool, error) {
	mid := strings.Trim(msg.MessageID, "<> ")
	if mid == "" {
		return false, nil
	}
	sent := models.NormalizeFolder(msg.Folder, msg.Flags) == models.FolderSent || msg.ProviderFolder == models.FolderSent
	batch := &pgx.Batch{}
	if !sent {
		if err := queueProbeObservation(batch, msg.EmailID, mid, msg.Folder, msg.Flags, at); err != nil {
			return false, err
		}
	}
	var id uuid.UUID
	var confirmed bool
	if !config.SelfHosted() && from != "" && (!sent || to != "") {
		batch.Queue(managedArrivalSQL, msg.EmailID, sent, from, to, mid, msg.Subject).QueryRow(func(row pgx.Row) error {
			err := row.Scan(&id, &confirmed)
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			return err
		})
	}
	if batch.Len() == 0 {
		return false, nil
	}
	if err := r.db.SendBatch(ctx, batch).Close(); err != nil || id == uuid.Nil {
		return false, err
	}
	if sent {
		if !confirmed {
			return false, ErrManagedConfirmation
		}
		return true, nil
	}
	folder := models.ClassifyPlacementLanding(msg.Folder, msg.Flags)
	if !confirmed {
		// The pending inbox event follows provider edits. Keep the first folder separately until verification.
		_, err := r.db.Exec(ctx, `UPDATE managed_placement_assignments m
 SET early_message_digest=sha256(convert_to($2,'UTF8')),early_landing=$3,early_observed_at=$4
 WHERE m.result_id=$1 AND m.early_observed_at IS NULL AND `+managedReceiptAllowedSQL, id, mid, folder, at)
		if err != nil {
			return false, err
		}
		return false, ErrManagedConfirmation
	}
	_, err := r.db.Exec(ctx, `WITH observation AS (
 SELECT m.result_id,
  CASE WHEN m.early_message_digest=sha256(convert_to($2,'UTF8')) THEN m.early_landing ELSE $3 END AS landing,
  CASE WHEN m.early_message_digest=sha256(convert_to($2,'UTF8')) THEN m.early_observed_at ELSE $4::timestamptz END AS observed
 FROM managed_placement_assignments m WHERE m.result_id=$1 AND `+managedReceiptAllowedSQL+`)
 UPDATE placement_results pr SET folder=o.landing,first_landing=o.landing,observed_at=o.observed,detected_at=o.observed
 FROM observation o WHERE pr.id=o.result_id AND pr.folder='pending' AND pr.first_landing IS NULL
 AND pr.sent_at IS NOT NULL AND btrim(pr.message_id,'<> ')=$2`, id, mid, folder, at)
	return true, err
}

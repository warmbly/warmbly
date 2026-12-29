package repository

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strconv"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/suppressvalue"
)

// SuppressionRepairOutcome is what a repair does, or would do, with one entry.
type SuppressionRepairOutcome string

const (
	// SuppressionRepairRewrite stores the address the entry names.
	SuppressionRepairRewrite SuppressionRepairOutcome = "rewrite"
	// SuppressionRepairMerge folds the entry into the one already at that address.
	SuppressionRepairMerge SuppressionRepairOutcome = "merge"
	// SuppressionRepairAmbiguous names no single address; a person decides.
	SuppressionRepairAmbiguous SuppressionRepairOutcome = "ambiguous"
	// SuppressionRepairLifted names an address somebody took off the list later; a person decides.
	SuppressionRepairLifted SuppressionRepairOutcome = "lifted_since"
	// SuppressionRepairSeparate keeps independently removable decisions apart.
	SuppressionRepairSeparate SuppressionRepairOutcome = "separate"
	// SuppressionRepairGone changed, expired or was removed while the repair ran.
	SuppressionRepairGone SuppressionRepairOutcome = "gone"
)

// suppressionRepairKey holds, in metadata, every entry a repair rewrote or folded in, as it was.
const suppressionRepairKey = "address_repair"

const suppressionRepairAttempts = 3

// SuppressionRepairRun carries the projected address state across pages of one workspace's preview.
type SuppressionRepairRun struct {
	Organization uuid.UUID
	Apply        bool
	planned      map[string]*repairEntry
}

// SuppressionRepairResult is one entry's outcome. ContactsUnsubscribed counts
// the contacts switched off with it, or that would be.
type SuppressionRepairResult struct {
	Outcome              SuppressionRepairOutcome
	ContactsUnsubscribed int64
}

// SuppressionRepairRepository rewrites address entries stored with a display
// name. Each entry is its own transaction, so a run can stop anywhere.
type SuppressionRepairRepository interface {
	OrganizationsWithSuppressions(ctx context.Context) ([]uuid.UUID, error)
	// Candidates reads one page of the organization's list. next is empty on the last page.
	Candidates(ctx context.Context, orgID uuid.UUID, after string, limit int) (found []uuid.UUID, next string, err error)
	// Repair decides one entry and, only with Apply, writes the decision.
	Repair(ctx context.Context, run *SuppressionRepairRun, id uuid.UUID) (SuppressionRepairResult, error)
}

type suppressionRepairRepository struct {
	db *pgxpool.Pool
}

func NewSuppressionRepairRepository(db *pgxpool.Pool) SuppressionRepairRepository {
	return &suppressionRepairRepository{db: db}
}

func (r *suppressionRepairRepository) OrganizationsWithSuppressions(ctx context.Context) ([]uuid.UUID, error) {
	rows, err := r.db.Query(ctx, `
		SELECT id FROM organizations o
		WHERE EXISTS (SELECT 1 FROM suppressed_recipients s WHERE s.organization_id = o.id)
		ORDER BY created_at, id`)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
}

func (r *suppressionRepairRepository) Candidates(ctx context.Context, orgID uuid.UUID, after string, limit int) ([]uuid.UUID, string, error) {
	rows, err := r.db.Query(ctx, `
		SELECT id, email, kind = 'email' AND (expires_at IS NULL OR expires_at > NOW())
		FROM suppressed_recipients
		WHERE organization_id = $1 AND email > $2
		ORDER BY email
		LIMIT $3`, orgID, after, limit)
	if err != nil {
		return nil, "", err
	}
	defer rows.Close()
	var found []uuid.UUID
	read, last := 0, ""
	for rows.Next() {
		var id uuid.UUID
		var stored string
		var active bool
		if err := rows.Scan(&id, &stored, &active); err != nil {
			return nil, "", err
		}
		read, last = read+1, stored
		if !active {
			continue
		}
		if addr, ok := repairAddress(stored); !ok || addr != stored {
			found = append(found, id)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, "", err
	}
	if read < limit {
		last = ""
	}
	return found, last, nil
}

func repairAddress(stored string) (string, bool) {
	addr, kind, ok := suppressvalue.Parse(stored)
	if !ok || kind != models.SuppressionKindEmail {
		return "", false
	}
	return addr, true
}

// Older audit entries and removals can carry a display name. Compare the parsed address exactly.
func liftedSince(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, addr string, createdAt time.Time) (bool, error) {
	rows, err := tx.Query(ctx, `
		SELECT email FROM suppression_lifts
		WHERE organization_id = $1 AND lifted_at >= $2
		UNION ALL
		SELECT metadata->>'value' FROM audit_logs
		WHERE organization_id = $1 AND created_at >= $2 AND entity_type = $3 AND action = $4
		  AND metadata->>'value' IS NOT NULL`,
		orgID, createdAt, string(models.AuditEntitySuppression), string(models.AuditActionDelete))
	if err != nil {
		return false, err
	}
	defer rows.Close()
	for rows.Next() {
		var removed string
		if err := rows.Scan(&removed); err != nil {
			return false, err
		}
		if value, ok := repairAddress(removed); ok && value == addr {
			return true, nil
		}
	}
	return false, rows.Err()
}

func (r *suppressionRepairRepository) Repair(ctx context.Context, run *SuppressionRepairRun, id uuid.UUID) (SuppressionRepairResult, error) {
	for attempt := 1; ; attempt++ {
		res, err := r.repairOnce(ctx, run, id)
		var pgErr *pgconn.PgError
		// An opt-out that landed at the address first, a deadlock or a held lock: decide again on what is there now.
		if attempt < suppressionRepairAttempts && errors.As(err, &pgErr) && slices.Contains([]string{"23505", "40P01", "55P03"}, pgErr.Code) {
			continue
		}
		return res, err
	}
}

// repairEntry is a suppression row with its metadata kept as stored.
type repairEntry struct {
	ID           uuid.UUID                      `json:"id"`
	Email        string                         `json:"email"`
	Reason       string                         `json:"reason"`
	Source       models.DeliverabilityEventType `json:"source"`
	CampaignID   *uuid.UUID                     `json:"campaign_id,omitempty"`
	ExpiresAt    *time.Time                     `json:"expires_at,omitempty"`
	Metadata     map[string]json.RawMessage     `json:"metadata,omitempty"`
	CreatedAt    time.Time                      `json:"created_at"`
	UpdatedAt    time.Time                      `json:"updated_at"`
	active       bool
	pendingReply bool
}

func readRepairEntry(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, match string, value any, lock bool) (*repairEntry, error) {
	query := `
		SELECT id, email, reason, source, campaign_id, expires_at, metadata, created_at, updated_at,
		       expires_at IS NULL OR expires_at > NOW(),
		       COALESCE(metadata->>'via' = 'reply' AND metadata->>'` + replyOptOutCheckKey + `' IS NULL, FALSE)
		FROM suppressed_recipients
		WHERE organization_id = $1 AND kind = 'email' AND ` + match
	if lock {
		query += ` FOR UPDATE`
	}
	var e repairEntry
	var metadata []byte
	err := tx.QueryRow(ctx, query, orgID, value).Scan(&e.ID, &e.Email, &e.Reason, &e.Source, &e.CampaignID, &e.ExpiresAt, &metadata, &e.CreatedAt, &e.UpdatedAt, &e.active, &e.pendingReply)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(metadata, &e.Metadata); err != nil {
		return nil, err
	}
	return &e, nil
}

func (r *suppressionRepairRepository) repairOnce(ctx context.Context, run *SuppressionRepairRun, id uuid.UUID) (SuppressionRepairResult, error) {
	var none SuppressionRepairResult
	orgID, apply := run.Organization, run.Apply
	opts := pgx.TxOptions{AccessMode: pgx.ReadOnly, IsoLevel: pgx.ReadCommitted}
	if apply {
		opts.AccessMode = pgx.ReadWrite
	}
	tx, err := r.db.BeginTx(ctx, opts)
	if err != nil {
		return none, err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if apply {
		if _, err := tx.Exec(ctx, `SET LOCAL lock_timeout = '5s'`); err != nil {
			return none, err
		}
	}

	entry, err := readRepairEntry(ctx, tx, orgID, `id = $2`, id, apply)
	if err != nil {
		return none, err
	}
	if entry == nil || !entry.active {
		return SuppressionRepairResult{Outcome: SuppressionRepairGone}, nil
	}
	addr, ok := repairAddress(entry.Email)
	if !ok {
		return SuppressionRepairResult{Outcome: SuppressionRepairAmbiguous}, nil
	}
	if addr == entry.Email {
		return SuppressionRepairResult{Outcome: SuppressionRepairGone}, nil
	}
	if entry.pendingReply {
		return SuppressionRepairResult{Outcome: SuppressionRepairSeparate}, nil
	}

	var existing *repairEntry
	if !apply {
		existing = run.planned[addr]
	}
	if existing == nil {
		existing, err = readRepairEntry(ctx, tx, orgID, `email = $2`, addr, apply)
		if err != nil {
			return none, err
		}
	}
	if apply && existing == nil {
		// Reserve the unique workspace/address key before taking a fresh snapshot of removals.
		if _, err := tx.Exec(ctx, `UPDATE suppressed_recipients SET email = $3 WHERE organization_id = $1 AND id = $2`, orgID, id, addr); err != nil {
			return none, err
		}
	}
	if apply {
		// Read history in a separate statement so it includes removals that committed while we waited.
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(public.suppression_repair_lock_key($1))`, orgID); err != nil {
			return none, err
		}
	}
	lifted, err := liftedSince(ctx, tx, orgID, addr, entry.CreatedAt)
	if err != nil {
		return none, err
	}
	if lifted {
		return SuppressionRepairResult{Outcome: SuppressionRepairLifted}, nil
	}
	if existing != nil && existing.active {
		// Resubscription and reply review each lift only their own decision.
		if existing.pendingReply ||
			(entry.Source == models.DeliverabilityEventUnsubscribe) != (existing.Source == models.DeliverabilityEventUnsubscribe) {
			return SuppressionRepairResult{Outcome: SuppressionRepairSeparate}, nil
		}
	}

	merged := mergeRepair(entry, existing)
	res := SuppressionRepairResult{Outcome: SuppressionRepairRewrite}
	if existing != nil {
		res.Outcome = SuppressionRepairMerge
	}
	// The flag never lapses, so only a newly effective permanent block clears it.
	clearFlag := merged.ExpiresAt == nil && (existing == nil || !existing.active || existing.ExpiresAt != nil)
	const matchContact = ` WHERE organization_id = $1 AND email <> '' AND LOWER(email) = $2`
	const contacts = matchContact + ` AND subscribed IS TRUE`
	if !apply {
		if clearFlag {
			err = tx.QueryRow(ctx, `SELECT COUNT(*) FROM contacts`+contacts, orgID, addr).Scan(&res.ContactsUnsubscribed)
			if err != nil {
				return none, err
			}
		}
		if run.planned == nil {
			run.planned = make(map[string]*repairEntry)
		}
		run.planned[addr] = &repairEntry{active: true, Source: merged.Source, ExpiresAt: merged.ExpiresAt}
		return res, nil
	}

	if existing != nil {
		if _, err := tx.Exec(ctx, `SELECT set_config('warmbly.merging_suppression', $1, true)`, entry.ID.String()); err != nil {
			return none, err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM suppressed_recipients WHERE organization_id = $1 AND id = $2`, orgID, entry.ID); err != nil {
			return none, err
		}
	}
	metadata, err := json.Marshal(merged.Metadata)
	if err != nil {
		return none, err
	}
	// A stale selection must never remove a newly combined or corrected entry.
	previousID := merged.ID
	err = tx.QueryRow(ctx, `
		UPDATE suppressed_recipients
		SET id = gen_random_uuid(), email = $3, reason = $4, source = $5, campaign_id = $6, expires_at = $7, metadata = $8, created_at = $9, updated_at = NOW()
		WHERE organization_id = $1 AND id = $2 RETURNING id`,
		orgID, merged.ID, addr, merged.Reason, merged.Source, merged.CampaignID, merged.ExpiresAt, metadata, merged.CreatedAt).Scan(&merged.ID)
	if err != nil {
		return none, err
	}
	if existing != nil {
		// Moving an existing decision to its new ID does not change the preview count.
		if _, err := tx.Exec(ctx, `UPDATE contacts SET subscription_suppression_id = $3`+matchContact+
			` AND subscription_suppression_id = $4`, orgID, addr, merged.ID, previousID); err != nil {
			return none, err
		}
	}
	if clearFlag {
		tag, err := tx.Exec(ctx, `UPDATE contacts SET subscribed = FALSE, subscription_suppression_id = $3, updated_at = NOW()`+contacts, orgID, addr, merged.ID)
		if err != nil {
			return none, err
		}
		res.ContactsUnsubscribed = tag.RowsAffected()
	}
	if _, err := tx.Exec(ctx, `
		INSERT INTO audit_logs (organization_id, action, entity_type, entity_id, changes, metadata)
		VALUES ($1, $2, $3, $4, $5, $6)`,
		orgID, string(models.AuditActionUpdate), string(models.AuditEntitySuppression), merged.ID,
		marshalAuditMap(map[string]string{"email": addr}),
		marshalAuditMap(map[string]string{
			"value": addr, "kind": string(models.SuppressionKindEmail), "source": string(merged.Source),
			"reason": "stored entry corrected to its address", "outcome": string(res.Outcome),
			"previous_value": entry.Email, "previous_id": entry.ID.String(), "previous_source": string(entry.Source),
			"contacts_unsubscribed": strconv.FormatInt(res.ContactsUnsubscribed, 10),
		})); err != nil {
		return none, err
	}
	if err := ctx.Err(); err != nil {
		return none, err
	}
	// Once COMMIT starts, let the CLI count its result even if the operator interrupts the run.
	commitCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	return res, tx.Commit(commitCtx)
}

// repairSourceRank orders who asked for a block: the recipient, the mail system, then the team.
var repairSourceRank = map[models.DeliverabilityEventType]int{
	models.DeliverabilityEventComplaint:   4,
	models.DeliverabilityEventUnsubscribe: 3,
	models.DeliverabilityEventBounce:      2,
	models.SuppressionSourceManual:        1,
}

// mergeRepair returns the row to keep: the strongest active entry's reason,
// source, campaign and date, the longest active expiry, and every original in
// the metadata. An expired entry contributes history only.
func mergeRepair(entry, existing *repairEntry) repairEntry {
	if existing == nil {
		out := *entry
		out.Metadata = repairMetadata(entry, entry)
		return out
	}
	winner := entry
	if existing.active && repairSourceRank[existing.Source] >= repairSourceRank[entry.Source] {
		winner = existing
	}
	out := *winner
	out.ID = existing.ID
	out.Metadata = repairMetadata(winner, entry, existing)
	if existing.active {
		if entry.ExpiresAt == nil || existing.ExpiresAt == nil {
			out.ExpiresAt = nil
		} else if out.ExpiresAt = entry.ExpiresAt; existing.ExpiresAt.After(*entry.ExpiresAt) {
			out.ExpiresAt = existing.ExpiresAt
		}
	}
	return out
}

func repairMetadata(winner *repairEntry, originals ...*repairEntry) map[string]json.RawMessage {
	out := map[string]json.RawMessage{}
	for k, v := range winner.Metadata {
		out[k] = v
	}
	var history []json.RawMessage
	for _, o := range originals {
		var earlier []json.RawMessage
		if json.Unmarshal(o.Metadata[suppressionRepairKey], &earlier) == nil {
			history = append(history, earlier...)
		}
		snapshot := *o
		snapshot.Metadata = map[string]json.RawMessage{}
		for k, v := range o.Metadata {
			if k != suppressionRepairKey {
				snapshot.Metadata[k] = v
			}
		}
		if raw, err := json.Marshal(snapshot); err == nil {
			history = append(history, raw)
		}
	}
	if raw, err := json.Marshal(history); err == nil {
		out[suppressionRepairKey] = raw
	}
	return out
}

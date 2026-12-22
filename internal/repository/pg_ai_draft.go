package repository

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
)

// ErrDraftExists is returned by CreateDraft when a pending draft already exists
// for the thread, or the inbound message was already drafted for (the partial
// unique indexes). The inbox agent treats it as "someone else already handled
// this reply" and stops without charging.
var ErrDraftExists = errors.New("a draft already exists for this thread or message")
var ErrDraftOutdated = errors.New("this message is no longer waiting for a reply")

// Upsert outcomes the caller maps to API errors.
var (
	// ErrDraftThreadNotFound: the org has no inbound message on the thread.
	ErrDraftThreadNotFound = errors.New("no inbound message on that thread")
	// ErrDraftAlreadySent: an approved draft already answers the newest inbound message.
	ErrDraftAlreadySent = errors.New("an approved draft already answers the newest inbound message")
	// ErrDraftDiscarded: a discarded draft already covers the newest inbound message.
	ErrDraftDiscarded = errors.New("a discarded draft already covers the newest inbound message")
	// ErrDraftMailboxNotAllowed: the draft's mailbox is outside AllowedMailboxes.
	ErrDraftMailboxNotAllowed = errors.New("the thread's mailbox is outside the caller's allowlist")
)

// upsertDraftAttempts bounds the retries after losing an insert race.
const upsertDraftAttempts = 3

// UpsertDraftParams is one externally written reply draft for a thread.
type UpsertDraftParams struct {
	ThreadID    string
	Body        string
	Model       string
	IntentClass string
	Confidence  float64
	// AllowedMailboxes limits the draft to these mailboxes; nil allows any.
	AllowedMailboxes []uuid.UUID
	// Subject replaces the reply subject resolved from the thread when set.
	Subject string
	// AnswerNewest anchors the draft on the thread's newest message even when one of
	// the workspace's mailboxes sent it, addressing that message's outside recipient.
	AnswerNewest bool
	// AttachmentIDs replaces the draft's files when set; nil keeps the pending draft's.
	// The caller has already checked they are the organization's.
	AttachmentIDs *[]uuid.UUID
}

// draftAttachments is what a write leaves on the draft: the new set when one is named, else current.
func (p UpsertDraftParams) draftAttachments(current []uuid.UUID) []uuid.UUID {
	if p.AttachmentIDs != nil {
		current = *p.AttachmentIDs
	}
	if current == nil {
		return []uuid.UUID{}
	}
	return current
}

// ReplyTarget is what a reply on a thread answers: the message, the mailbox holding
// it, the outside party it goes to, its subject and the Message-ID it names.
type ReplyTarget struct {
	MessageID uuid.UUID
	MailboxID uuid.UUID
	To        string
	Subject   string
	InReplyTo string
}

// AIDraftRepository stores the inbox agent's suggested replies awaiting human
// review. Drafts are inert data: nothing here sends mail.
type AIDraftRepository interface {
	// CreateDraft inserts a pending draft. Returns ErrDraftExists when a pending
	// draft for the thread (or a draft for the same inbound message) already
	// exists, so the caller can stop without double-drafting or double-charging.
	CreateDraft(ctx context.Context, d *models.AIThreadDraft) error
	DraftEligibility(ctx context.Context, orgID uuid.UUID, threadID string, sourceID uuid.UUID) (DraftEligibility, error)
	RecordDraftSkip(ctx context.Context, orgID, sourceID uuid.UUID, reason string) (bool, error)
	// DeleteDraft removes a draft by id (used to unwind a reserved row when the
	// credit charge fails, so no orphan pending draft lingers).
	DeleteDraft(ctx context.Context, id uuid.UUID) error
	// GetDraft returns one draft scoped to the org, or nil when absent.
	GetDraft(ctx context.Context, orgID, id uuid.UUID) (*models.AIThreadDraft, error)
	// PendingDraftForThread returns the thread's pending draft (at most one), or nil when none.
	PendingDraftForThread(ctx context.Context, orgID uuid.UUID, threadID string) (*models.AIThreadDraft, error)
	// ListPendingDrafts returns the org's pending drafts, newest first.
	ListPendingDrafts(ctx context.Context, orgID uuid.UUID, limit int) ([]models.AIThreadDraft, error)
	ListPendingDraftsForThread(ctx context.Context, orgID uuid.UUID, threadID string) ([]models.AIThreadDraft, error)
	// CountPendingDrafts returns the org's pending-draft count (the unibox badge).
	CountPendingDrafts(ctx context.Context, orgID uuid.UUID) (int64, error)
	// SetDraftStatus transitions a PENDING draft to approved/discarded. Returns
	// false when the draft is missing or already resolved (idempotent human action).
	SetDraftStatus(ctx context.Context, orgID, id uuid.UUID, status string) (bool, error)
	// RecoverFailedApproval restores the draft unless a newer verdict has ruled it out.
	RecoverFailedApproval(ctx context.Context, orgID, id uuid.UUID) (*models.UniboxThreadRef, error)
	// A restricted approval requires the sending mailbox and the entire conversation.
	ClaimDraftForApproval(ctx context.Context, orgID, id uuid.UUID, allowed []uuid.UUID, expectedSubject *string) (*models.AIThreadDraft, error)
	// UpsertPendingDraftForThread writes a reply draft for the org's newest inbound
	// message on the thread: it replaces the body of the thread's pending draft, or
	// inserts a pending one filled like the inbox agent's. Approved and discarded
	// drafts are never touched. created reports an insert.
	UpsertPendingDraftForThread(ctx context.Context, orgID uuid.UUID, p UpsertDraftParams) (d *models.AIThreadDraft, created bool, err error)
	// ReplyTargetForThread resolves who a reply on the thread goes to: the sender of
	// its newest message, or that message's outside recipient when the workspace sent it.
	ReplyTargetForThread(ctx context.Context, orgID uuid.UUID, threadID string) (*ReplyTarget, error)
	// SettlePendingDraftForThread resolves the thread's pending draft once a reply on the thread is
	// queued: approved when the reply carries the draft's text and every file it lists, discarded when
	// the text differs. A reply with the draft's text but without some of its files leaves the draft
	// pending, so those files stay in front of a reviewer. reviewed, when set, is the draft id the
	// sender was shown (uuid.Nil for none); a draft that now lists files under another id is left
	// pending too, since its files were never shown. nil when nothing was resolved.
	SettlePendingDraftForThread(ctx context.Context, orgID uuid.UUID, threadID, sentBody string, sentAttachments []uuid.UUID, reviewed *uuid.UUID) (*models.AIThreadDraft, error)
}

type aiDraftRepository struct {
	db *pgxpool.Pool
}

func NewAIDraftRepository(db *pgxpool.Pool) AIDraftRepository {
	return &aiDraftRepository{db: db}
}

const aiDraftCols = `id, organization_id, email_account_id, owner_user_id, thread_id, source_message_id,
	contact_id, campaign_id, to_addr, subject, in_reply_to, body, intent_class, confidence, model, status,
	created_at, updated_at, automatic_reply, attachment_ids`

func scanAIDraft(row pgx.Row, d *models.AIThreadDraft) error {
	return row.Scan(&d.ID, &d.OrganizationID, &d.EmailAccountID, &d.OwnerUserID, &d.ThreadID, &d.SourceMessageID,
		&d.ContactID, &d.CampaignID, &d.ToAddr, &d.Subject, &d.InReplyTo, &d.Body, &d.IntentClass, &d.Confidence,
		&d.Model, &d.Status, &d.CreatedAt, &d.UpdatedAt, &d.AutomaticReply, &d.AttachmentIDs)
}

// Recheck at insertion because someone may have replied while the model was running.
func currentDraftSource(org, thread, source string) string {
	return unansweredDraftSource(org, thread, source, "src.folder = 'inbox' AND src.provider_folder NOT IN ('sent','drafts') AND NOT src.automated AND NOT "+workspaceSenderSQL("src.from_addr", org))
}

// An explicit draft can answer an archived message. Only automatic creation requires Inbox.
func unansweredDraftSource(org, thread, source, eligible string) string {
	return fmt.Sprintf(`EXISTS (
		SELECT 1 FROM unibox_emails src
		JOIN email_accounts account ON account.id = src.email_id AND account.organization_id = %[1]s
		WHERE src.id = %[3]s AND COALESCE(NULLIF(src.thread_id, ''), src.id::text) = %[2]s AND %[4]s
		  AND NOT EXISTS (
			SELECT 1 FROM email_tasks et JOIN tasks t ON t.id = et.task_id
			JOIN email_accounts sender ON sender.id = t.email_account_id
			WHERE sender.organization_id = %[1]s AND et.thread_id = %[2]s
			  AND ((t.send_result_state = 'sent' AND COALESCE(t.confirmed_sent_at, t.completed_at, t.created_at) >= src.internal_date)
			    OR (t.send_result_state IS DISTINCT FROM 'sent' AND t.send_result_state IS DISTINCT FROM 'failed'
			        AND t.status IN ('pending', 'active', 'completed') AND t.created_at >= src.internal_date))
		  )
		  AND NOT EXISTS (
			SELECT 1 FROM unibox_emails newer
			JOIN email_accounts mb ON mb.id = newer.email_id AND mb.organization_id = %[1]s
			WHERE newer.thread_id = %[2]s AND newer.folder NOT IN ('drafts','spam','trash') AND NOT newer.filed_forward
			  AND (newer.internal_date, newer.id) > (src.internal_date, src.id)
		  )
	)`, org, thread, source, eligible)
}

type DraftEligibility struct {
	Current        bool
	StartedHere    bool
	AlreadyDrafted bool
}

func (r *aiDraftRepository) DraftEligibility(ctx context.Context, orgID uuid.UUID, threadID string, sourceID uuid.UUID) (DraftEligibility, error) {
	return draftEligibility(ctx, r.db, orgID, threadID, sourceID)
}

func draftEligibility(ctx context.Context, q draftQuerier, orgID uuid.UUID, threadID string, sourceID uuid.UUID) (DraftEligibility, error) {
	var state DraftEligibility
	var direct, flags []string
	var firstDate time.Time
	err := q.QueryRow(ctx, `
		SELECT `+currentDraftSource("$1", "$2", "$3")+`,
			ue.folder = 'sent' OR ue.provider_folder = 'sent',
			EXISTS (SELECT 1 FROM ai_thread_drafts
				WHERE organization_id = $1 AND ((thread_id = $2 AND status = 'pending') OR source_message_id = $3)),
			ue.in_reply_to, ue.flags, ue.internal_date
		FROM unibox_emails ue JOIN email_accounts ea ON ea.id = ue.email_id
		WHERE ea.organization_id = $1 AND ue.thread_id = $2
		  AND ue.folder NOT IN ('drafts','spam','trash') AND NOT ue.filed_forward
		ORDER BY ue.internal_date, ue.id LIMIT 1`, orgID, threadID, sourceID).
		Scan(&state.Current, &state.StartedHere, &state.AlreadyDrafted, &direct, &flags, &firstDate)
	if errors.Is(err, pgx.ErrNoRows) {
		return state, nil
	}
	if err != nil || state.StartedHere || !state.Current || state.AlreadyDrafted {
		return state, err
	}

	// Without a synced Sent copy the first message can still name our send.
	if parents := mailhdr.ThreadParentIDs(direct, flags); len(parents) > 0 {
		err = q.QueryRow(ctx, `SELECT EXISTS (
			SELECT 1 FROM tasks t JOIN email_accounts sender ON sender.id = t.email_account_id
			WHERE sender.organization_id = $1 AND t.task_type IN ('campaign','email')
			  AND t.send_result_state = 'sent' AND COALESCE(t.confirmed_sent_at, t.created_at) <= $3
			  AND btrim(t.message_id, '<>') = ANY($2::text[])
		)`, orgID, parents, firstDate).Scan(&state.StartedHere)
	}
	return state, err
}

func (r *aiDraftRepository) RecordDraftSkip(ctx context.Context, orgID, sourceID uuid.UUID, reason string) (bool, error) {
	res, err := r.db.Exec(ctx, `UPDATE unibox_emails m SET ai_draft_skip_reason = $3
		FROM email_accounts ea WHERE ea.organization_id = $1 AND m.email_id = ea.id AND m.id = $2
		  AND m.ai_draft_skip_reason IS DISTINCT FROM $3
		  AND NOT EXISTS (SELECT 1 FROM ai_thread_drafts WHERE organization_id = $1 AND source_message_id = $2)`,
		orgID, sourceID, reason)
	return res.RowsAffected() > 0, err
}

// Copies of one RFC message may have different thread IDs in different mailboxes.
func lockDraftSource(ctx context.Context, tx pgx.Tx, source string, args ...any) error {
	return lockUniboxThreads(ctx, tx, `
		WITH source(organization_id, thread_id, message_id) AS (`+source+`)
		SELECT organization_id, thread_id FROM source
		UNION ALL
		SELECT organization_id, 'message:' || message_id FROM source WHERE message_id <> ''`, args...)
}

func (r *aiDraftRepository) CreateDraft(ctx context.Context, d *models.AIThreadDraft) error {
	if d.ID == uuid.Nil {
		d.ID = uuid.New()
	}
	now := time.Now().UTC()
	d.CreatedAt = now
	d.UpdatedAt = now
	if d.Status == "" {
		d.Status = models.AIDraftPending
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if err := lockDraftSource(ctx, tx, `
		SELECT ea.organization_id, m.thread_id, m.message_id
		FROM unibox_emails m JOIN email_accounts ea ON ea.id = m.email_id
		WHERE ea.organization_id = $1 AND m.id = $2`, d.OrganizationID, d.SourceMessageID); err != nil {
		return err
	}
	// Sync can reveal an older external opener while a non-campaign draft is being written.
	if d.CampaignID == nil {
		if d.SourceMessageID == nil {
			return ErrDraftOutdated
		}
		state, err := draftEligibility(ctx, tx, d.OrganizationID, d.ThreadID, *d.SourceMessageID)
		if err != nil {
			return err
		}
		if state.AlreadyDrafted {
			return ErrDraftExists
		}
		if !state.Current || !state.StartedHere {
			return ErrDraftOutdated
		}
	}
	result, err := tx.Exec(ctx, `
		INSERT INTO ai_thread_drafts
			(id, organization_id, email_account_id, owner_user_id, thread_id, source_message_id,
			 contact_id, campaign_id, to_addr, subject, in_reply_to, body, intent_class, confidence, model, status,
			 created_at, updated_at, automatic_reply)
		SELECT $1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$17,$18
		WHERE `+currentDraftSource("$2", "$5", "$6")+`
		  AND NOT EXISTS (
			SELECT 1 FROM inbox_tag_results t JOIN unibox_emails m ON m.message_id = t.message_id
			WHERE t.organization_id = $2 AND m.id = $6 AND t.message_id <> ''
			  AND t.status = 'complete' AND t.draft_skip_reason IS NOT NULL
		  )`,
		d.ID, d.OrganizationID, d.EmailAccountID, d.OwnerUserID, d.ThreadID, d.SourceMessageID,
		d.ContactID, d.CampaignID, d.ToAddr, d.Subject, d.InReplyTo, d.Body, d.IntentClass, d.Confidence, d.Model, d.Status,
		now, d.AutomaticReply)
	if isUniqueViolation(err) {
		return ErrDraftExists
	}
	if err != nil {
		return err
	}
	if result.RowsAffected() == 0 {
		return ErrDraftOutdated
	}
	return tx.Commit(ctx)
}

func (r *aiDraftRepository) DeleteDraft(ctx context.Context, id uuid.UUID) error {
	_, err := r.db.Exec(ctx, `DELETE FROM ai_thread_drafts WHERE id = $1`, id)
	return err
}

func (r *aiDraftRepository) GetDraft(ctx context.Context, orgID, id uuid.UUID) (*models.AIThreadDraft, error) {
	var d models.AIThreadDraft
	row := r.db.QueryRow(ctx, `SELECT `+aiDraftCols+` FROM ai_thread_drafts WHERE id = $1 AND organization_id = $2`, id, orgID)
	if err := scanAIDraft(row, &d); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return &d, nil
}

func (r *aiDraftRepository) PendingDraftForThread(ctx context.Context, orgID uuid.UUID, threadID string) (*models.AIThreadDraft, error) {
	var d models.AIThreadDraft
	row := r.db.QueryRow(ctx, `SELECT `+aiDraftCols+` FROM ai_thread_drafts
		WHERE organization_id = $1 AND thread_id = $2 AND status = 'pending'`, orgID, threadID)
	if err := scanAIDraft(row, &d); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return &d, nil
}

func (r *aiDraftRepository) ListPendingDrafts(ctx context.Context, orgID uuid.UUID, limit int) ([]models.AIThreadDraft, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	return r.listPending(ctx, orgID, "", limit)
}

func (r *aiDraftRepository) ListPendingDraftsForThread(ctx context.Context, orgID uuid.UUID, threadID string) ([]models.AIThreadDraft, error) {
	return r.listPending(ctx, orgID, threadID, 1)
}

func (r *aiDraftRepository) listPending(ctx context.Context, orgID uuid.UUID, threadID string, limit int) ([]models.AIThreadDraft, error) {
	rows, err := r.db.Query(ctx, `SELECT `+aiDraftCols+`
		FROM ai_thread_drafts
		WHERE organization_id = $1 AND status = 'pending' AND ($3::text = '' OR thread_id = $3)
		ORDER BY created_at DESC LIMIT $2`, orgID, limit, threadID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []models.AIThreadDraft{}
	for rows.Next() {
		var d models.AIThreadDraft
		if err := scanAIDraft(rows, &d); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

func (r *aiDraftRepository) CountPendingDrafts(ctx context.Context, orgID uuid.UUID) (int64, error) {
	var n int64
	err := r.db.QueryRow(ctx, `SELECT COUNT(*) FROM ai_thread_drafts WHERE organization_id = $1 AND status = 'pending'`, orgID).Scan(&n)
	return n, err
}

func (r *aiDraftRepository) SetDraftStatus(ctx context.Context, orgID, id uuid.UUID, status string) (bool, error) {
	tag, err := r.db.Exec(ctx, `
		UPDATE ai_thread_drafts SET status = $3, automatic_reply = '', updated_at = NOW()
		WHERE id = $1 AND organization_id = $2 AND status = 'pending'`, id, orgID, status)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

func (r *aiDraftRepository) ClaimDraftForApproval(ctx context.Context, orgID, id uuid.UUID, allowed []uuid.UUID, expectedSubject *string) (*models.AIThreadDraft, error) {
	restricted := allowed != nil
	if !restricted {
		allowed = []uuid.UUID{}
	}
	var d models.AIThreadDraft
	// One statement: it waits on an upsert holding the row and returns the version it claimed.
	err := scanAIDraft(r.db.QueryRow(ctx, `
		UPDATE ai_thread_drafts d SET status = 'approved', automatic_reply = '', updated_at = NOW()
		WHERE d.id = $1 AND d.organization_id = $2 AND d.status = 'pending'
		  AND (NOT $3::boolean OR (d.email_account_id = ANY($4::uuid[]) AND d.thread_id <> '' AND (
			SELECT bool_and(m.email_id = ANY($4)) FROM unibox_emails m JOIN email_accounts ea ON ea.id = m.email_id
			WHERE ea.organization_id = $2
			  AND (m.thread_id = d.thread_id OR (m.thread_id = '' AND m.id::text = d.thread_id))
		  )))
		  AND ($5::text IS NULL OR d.subject = $5::text)
		RETURNING `+aiDraftCols, id, orgID, restricted, allowed, expectedSubject), &d)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &d, nil
}

func (r *aiDraftRepository) SettlePendingDraftForThread(ctx context.Context, orgID uuid.UUID, threadID, sentBody string, sentAttachments []uuid.UUID, reviewed *uuid.UUID) (*models.AIThreadDraft, error) {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var cur models.AIThreadDraft
	err = scanAIDraft(tx.QueryRow(ctx, `SELECT `+aiDraftCols+`
		FROM ai_thread_drafts
		WHERE organization_id = $1 AND thread_id = $2 AND status = 'pending'
		FOR UPDATE`, orgID, threadID), &cur)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	// A change to a draft's files gives it a new id, so files under an id the
	// sender was not shown were added after their form opened. Neither approve
	// nor discard: the draft stays pending for someone to review its files.
	if reviewed != nil && cur.ID != *reviewed && len(cur.AttachmentIDs) > 0 {
		return nil, nil
	}
	status := models.AIDraftDiscarded
	if sameReplyText(cur.Body, sentBody) {
		// The draft's text went without some of its files, for example from a
		// form opened before the files were added. Approving would hide them.
		if !carriesAll(sentAttachments, cur.AttachmentIDs) {
			return nil, nil
		}
		status = models.AIDraftApproved
	}
	var d models.AIThreadDraft
	if err := scanAIDraft(tx.QueryRow(ctx, `
		UPDATE ai_thread_drafts SET status = $3, automatic_reply = '', updated_at = NOW()
		WHERE id = $1 AND organization_id = $2 AND status = 'pending'
		RETURNING `+aiDraftCols, cur.ID, orgID, status), &d); err != nil {
		return nil, err
	}
	return &d, tx.Commit(ctx)
}

// carriesAll reports whether sent includes every id in want.
func carriesAll(sent, want []uuid.UUID) bool {
	have := make(map[uuid.UUID]bool, len(sent))
	for _, id := range sent {
		have[id] = true
	}
	for _, id := range want {
		if !have[id] {
			return false
		}
	}
	return true
}

// sameReplyText compares two reply bodies ignoring line endings and surrounding whitespace.
func sameReplyText(a, b string) bool {
	norm := func(s string) string { return strings.TrimSpace(strings.ReplaceAll(s, "\r\n", "\n")) }
	return norm(a) == norm(b)
}

func (r *aiDraftRepository) RecoverFailedApproval(ctx context.Context, orgID, id uuid.UUID) (*models.UniboxThreadRef, error) {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)
	if err := lockDraftSource(ctx, tx, `
		SELECT d.organization_id, d.thread_id, m.message_id FROM ai_thread_drafts d
		LEFT JOIN unibox_emails m ON m.id = d.source_message_id
		  AND m.email_id IN (SELECT id FROM email_accounts WHERE organization_id = $1)
		WHERE d.organization_id = $1 AND d.id = $2`, orgID, id); err != nil {
		return nil, err
	}

	// A verdict can have arrived while the send held the approval claim.
	var ref models.UniboxThreadRef
	err = tx.QueryRow(ctx, `
		WITH decision AS (
			SELECT d.id, m.id AS source_id, COALESCE(m.email_id, d.email_account_id) AS mailbox_id,
				t.draft_skip_reason, EXISTS (
					SELECT 1 FROM ai_thread_drafts newer
					WHERE newer.organization_id = $1 AND newer.thread_id = d.thread_id AND newer.status = 'pending'
				) OR (d.source_message_id IS NOT NULL AND COALESCE(m.provider_folder, '') <> 'sent'
					AND NOT `+unansweredDraftSource("$1", "d.thread_id", "d.source_message_id", "src.folder NOT IN ('drafts','spam','trash')")+`) AS superseded
			FROM ai_thread_drafts d
			LEFT JOIN unibox_emails m ON m.id = d.source_message_id
				AND m.email_id IN (SELECT id FROM email_accounts WHERE organization_id = $1)
			LEFT JOIN inbox_tag_results t ON t.organization_id = $1 AND t.message_id = m.message_id
				AND t.message_id <> '' AND t.status = 'complete'
			WHERE d.organization_id = $1 AND d.id = $2
		), recovered AS (
			UPDATE ai_thread_drafts d SET automatic_reply = '', updated_at = NOW(),
				status = CASE WHEN x.draft_skip_reason IS NULL AND NOT x.superseded THEN 'pending' ELSE 'discarded' END
			FROM decision x
			WHERE d.id = x.id AND d.organization_id = $1 AND d.status = 'approved'
			RETURNING d.organization_id, d.thread_id, x.mailbox_id, x.source_id, x.draft_skip_reason
		), explained AS (
			UPDATE unibox_emails m SET ai_draft_skip_reason = r.draft_skip_reason
			FROM recovered r WHERE m.id = r.source_id AND r.draft_skip_reason IS NOT NULL
		)
		SELECT organization_id, mailbox_id, thread_id FROM recovered`, orgID, id).
		Scan(&ref.OrganizationID, &ref.EmailAccountID, &ref.ThreadID)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &ref, tx.Commit(ctx)
}

// draftInbound is the message a draft answers, with its mailbox owner, the outside
// party the reply goes to and the reply subject.
type draftInbound struct {
	id        uuid.UUID
	emailID   uuid.UUID
	ownerID   uuid.UUID
	party     string
	messageID string
	subject   string
	arrivedAt time.Time
}

func (r *aiDraftRepository) UpsertPendingDraftForThread(ctx context.Context, orgID uuid.UUID, p UpsertDraftParams) (*models.AIThreadDraft, bool, error) {
	var err error
	for range upsertDraftAttempts {
		var d *models.AIThreadDraft
		var created bool
		d, created, err = r.upsertPendingDraftOnce(ctx, orgID, p)
		// ErrDraftExists means a concurrent insert won; the next pass finds its row.
		if !errors.Is(err, ErrDraftExists) {
			return d, created, err
		}
	}
	return nil, false, err
}

func mailboxInList(allowed []uuid.UUID, id uuid.UUID) bool {
	if allowed == nil {
		return true
	}
	for _, a := range allowed {
		if a == id {
			return true
		}
	}
	return false
}

func (r *aiDraftRepository) upsertPendingDraftOnce(ctx context.Context, orgID uuid.UUID, p UpsertDraftParams) (*models.AIThreadDraft, bool, error) {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return nil, false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if err := lockUniboxThread(ctx, tx, orgID, p.ThreadID); err != nil {
		return nil, false, err
	}
	in, err := replyAnchor(ctx, tx, orgID, p.ThreadID, p.AnswerNewest)
	if err != nil {
		return nil, false, err
	}
	subject := in.subject
	if p.Subject != "" {
		subject = p.Subject
	}
	if !mailboxInList(p.AllowedMailboxes, in.emailID) {
		return nil, false, ErrDraftMailboxNotAllowed
	}

	// Lock the thread's draft, a pending one first, so a concurrent approve waits.
	var cur models.AIThreadDraft
	err = scanAIDraft(tx.QueryRow(ctx, `SELECT `+aiDraftCols+`
		FROM ai_thread_drafts
		WHERE organization_id = $1 AND thread_id = $2
		ORDER BY (status = 'pending') DESC, created_at DESC, id DESC
		LIMIT 1 FOR UPDATE`, orgID, p.ThreadID), &cur)
	hasCur := err == nil
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return nil, false, err
	}

	// A pending draft on an older message is retargeted unless a resolved draft covers the newest.
	pending := hasCur && cur.Status == models.AIDraftPending
	retarget := pending && (cur.SourceMessageID == nil || *cur.SourceMessageID != in.id)
	if !pending || retarget {
		if err := resolvedDraftBlock(ctx, tx, orgID, p.ThreadID, in); err != nil {
			return nil, false, err
		}
	}

	if pending {
		if !mailboxInList(p.AllowedMailboxes, cur.EmailAccountID) {
			return nil, false, ErrDraftMailboxNotAllowed
		}
		var d models.AIThreadDraft
		attachments := p.draftAttachments(cur.AttachmentIDs)
		if !retarget {
			// A changed file set takes a new id too: an approval names the id the
			// reviewer saw, so it then finds nothing rather than sending files
			// the reviewer never saw. A body change keeps the id, as before.
			if err := scanAIDraft(tx.QueryRow(ctx, `
				UPDATE ai_thread_drafts
				SET automatic_reply = '', id = CASE WHEN attachment_ids IS DISTINCT FROM $8::uuid[] THEN gen_random_uuid() ELSE id END,
				    body = $2, model = $3, intent_class = $4, confidence = $5, subject = $7, attachment_ids = $8, updated_at = NOW()
				WHERE id = $1 AND organization_id = $6 AND status = 'pending'
				RETURNING `+aiDraftCols, cur.ID, p.Body, p.Model, p.IntentClass, p.Confidence, orgID, subject, attachments), &d); err != nil {
				return nil, false, err
			}
			return &d, false, tx.Commit(ctx)
		}
		// Re-point recipient, subject, threading, sender links and mailbox at the newest message,
		// under a new id so an approval of the version a reviewer saw finds nothing to send.
		contactID := contactForDraft(ctx, tx, orgID, in.party)
		var campaignID *uuid.UUID
		if contactID != nil {
			campaignID = campaignForDraft(ctx, tx, orgID, *contactID)
		}
		if err := scanAIDraft(tx.QueryRow(ctx, `
			UPDATE ai_thread_drafts
			SET automatic_reply = '', id = gen_random_uuid(), body = $2, model = $3, intent_class = $4, confidence = $5,
			    source_message_id = $6, to_addr = $7, subject = $8, in_reply_to = $9,
			    contact_id = $10, campaign_id = $11, email_account_id = $12, owner_user_id = $13, attachment_ids = $15,
			    updated_at = NOW()
			WHERE id = $1 AND organization_id = $14 AND status = 'pending'
			RETURNING `+aiDraftCols, cur.ID, p.Body, p.Model, p.IntentClass, p.Confidence,
			in.id, in.party, subject, in.messageID, contactID, campaignID, in.emailID, in.ownerID, orgID, attachments), &d); err != nil {
			return nil, false, err
		}
		return &d, false, tx.Commit(ctx)
	}

	d := models.AIThreadDraft{
		ID:              uuid.New(),
		OrganizationID:  orgID,
		EmailAccountID:  in.emailID,
		OwnerUserID:     in.ownerID,
		ThreadID:        p.ThreadID,
		SourceMessageID: &in.id,
		ToAddr:          in.party,
		Subject:         subject,
		InReplyTo:       in.messageID,
		Body:            p.Body,
		IntentClass:     p.IntentClass,
		Confidence:      p.Confidence,
		Model:           p.Model,
		Status:          models.AIDraftPending,
		AttachmentIDs:   p.draftAttachments(nil),
	}
	d.ContactID = contactForDraft(ctx, tx, orgID, in.party)
	if d.ContactID != nil {
		d.CampaignID = campaignForDraft(ctx, tx, orgID, *d.ContactID)
	}
	now := time.Now().UTC()
	d.CreatedAt, d.UpdatedAt = now, now
	_, err = tx.Exec(ctx, `
		INSERT INTO ai_thread_drafts
			(id, organization_id, email_account_id, owner_user_id, thread_id, source_message_id,
			 contact_id, campaign_id, to_addr, subject, in_reply_to, body, intent_class, confidence, model, status,
			 created_at, updated_at, attachment_ids)
		VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$17,$18)`,
		d.ID, d.OrganizationID, d.EmailAccountID, d.OwnerUserID, d.ThreadID, d.SourceMessageID,
		d.ContactID, d.CampaignID, d.ToAddr, d.Subject, d.InReplyTo, d.Body, d.IntentClass, d.Confidence, d.Model, d.Status, now,
		d.AttachmentIDs)
	if isUniqueViolation(err) {
		return nil, false, ErrDraftExists
	}
	if err != nil {
		return nil, false, err
	}
	return &d, true, tx.Commit(ctx)
}

// resolvedDraftBlock refuses a draft when a resolved one already answers the message:
// by source message, or by creation time only for legacy rows that name none.
func resolvedDraftBlock(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, threadID string, in *draftInbound) error {
	var status string
	err := tx.QueryRow(ctx, `
		SELECT status FROM ai_thread_drafts
		WHERE organization_id = $1
		  AND status <> 'pending'
		  AND (source_message_id = $2 OR (source_message_id IS NULL AND thread_id = $3 AND created_at >= $4))
		ORDER BY (status = 'approved') DESC, created_at DESC
		LIMIT 1`, orgID, in.id, threadID, in.arrivedAt).Scan(&status)
	switch {
	case err == nil && status == models.AIDraftApproved:
		return ErrDraftAlreadySent
	case err == nil:
		return ErrDraftDiscarded
	case errors.Is(err, pgx.ErrNoRows):
		return nil
	}
	return err
}

func (r *aiDraftRepository) ReplyTargetForThread(ctx context.Context, orgID uuid.UUID, threadID string) (*ReplyTarget, error) {
	in, err := replyAnchor(ctx, r.db, orgID, threadID, true)
	if err != nil {
		return nil, err
	}
	return &ReplyTarget{MessageID: in.id, MailboxID: in.emailID, To: in.party, Subject: in.subject, InReplyTo: in.messageID}, nil
}

// draftQuerier is a transaction or the pool.
type draftQuerier interface {
	QueryRow(ctx context.Context, sql string, args ...any) pgx.Row
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
}

// replyThreadScan bounds how many of a thread's newest messages resolve a reply.
const replyThreadScan = 200

// threadMessage is one message of a thread as replyAnchor reads it.
type threadMessage struct {
	draftInbound
	outbound   bool
	automated  bool
	from       string
	recipients []string
	rawSubject string
}

// replyAnchor is the message a reply on the thread answers and the outside party it goes to.
// By default that is the newest message from outside the workspace; with newest it is the
// newest message, addressed to its first outside recipient when a workspace mailbox sent it.
// The subject is the anchor's, or the newest human message's when the anchor is an auto-reply.
func replyAnchor(ctx context.Context, q draftQuerier, orgID uuid.UUID, threadID string, newest bool) (*draftInbound, error) {
	rows, err := q.Query(ctx, `
		SELECT ue.id, ue.email_id, ea.user_id, ue.folder = 'sent', ue.from_addr, ue.to_addr || ue.cc,
		       ue.message_id, ue.subject, ue.internal_date,
		       EXISTS (SELECT 1 FROM reply_intents ri
		               WHERE ri.organization_id = $1 AND ri.metadata->>'unibox_message_id' = ue.id::text
		                 AND ri.intent IN ('out_of_office', 'automated'))
		FROM unibox_emails ue
		JOIN email_accounts ea ON ea.id = ue.email_id
		WHERE ea.organization_id = $1
		  AND COALESCE(NULLIF(ue.thread_id, ''), ue.id::text) = $2
		  AND ue.folder NOT IN ('drafts', 'spam', 'trash')
		ORDER BY ue.internal_date DESC, ue.id DESC
		LIMIT $3`, orgID, threadID, replyThreadScan)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var msgs []threadMessage
	var addrs []string
	for rows.Next() {
		var m threadMessage
		var from, recipients []string
		if err := rows.Scan(&m.id, &m.emailID, &m.ownerID, &m.outbound, &from, &recipients,
			&m.messageID, &m.rawSubject, &m.arrivedAt, &m.automated); err != nil {
			return nil, err
		}
		if len(from) > 0 {
			m.from = bareAddress(from[0])
		}
		for _, a := range recipients {
			if b := bareAddress(a); b != "" {
				m.recipients = append(m.recipients, b)
			}
		}
		addrs = append(append(addrs, m.from), m.recipients...)
		msgs = append(msgs, m)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	own, err := workspaceAddresses(ctx, q, orgID, addrs)
	if err != nil {
		return nil, err
	}
	for i := range msgs {
		m := &msgs[i]
		switch {
		case !m.outbound && m.from != "" && !own[m.from]:
			m.party = m.from
		case newest && (m.outbound || own[m.from]):
			for _, a := range m.recipients {
				if !own[a] {
					m.party = a
					break
				}
			}
		}
		if m.party == "" {
			continue
		}
		subject := m.rawSubject
		if m.automated {
			for _, h := range msgs {
				if !h.automated && strings.TrimSpace(h.rawSubject) != "" {
					subject = h.rawSubject
					break
				}
			}
		}
		m.subject = mailhdr.ReplySubject(subject)
		return &m.draftInbound, nil
	}
	return nil, ErrDraftThreadNotFound
}

// workspaceAddresses reports which of addrs belong to one of the org's mailboxes.
func workspaceAddresses(ctx context.Context, q draftQuerier, orgID uuid.UUID, addrs []string) (map[string]bool, error) {
	own := map[string]bool{}
	if len(addrs) == 0 {
		return own, nil
	}
	rows, err := q.Query(ctx, `
		SELECT lower(email) FROM email_accounts WHERE organization_id = $1 AND lower(email) = ANY($2)
		UNION
		SELECT lower(send_as_email) FROM email_accounts
		WHERE organization_id = $1 AND send_as_email <> '' AND lower(send_as_email) = ANY($2)`, orgID, addrs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var a string
		if err := rows.Scan(&a); err != nil {
			return nil, err
		}
		own[a] = true
	}
	return own, rows.Err()
}

// bareAddress is the lowercased address of a header entry.
func bareAddress(s string) string {
	return strings.ToLower(strings.Trim(mailhdr.Bare(strings.TrimSpace(s)), "<>"))
}

// contactForDraft is the org's contact for the sender, nil when there is none.
func contactForDraft(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, email string) *uuid.UUID {
	var id uuid.UUID
	err := tx.QueryRow(ctx, `
		SELECT id FROM contacts
		WHERE organization_id = $1 AND lower(email) = $2
		ORDER BY created_at DESC LIMIT 1`, orgID, email).Scan(&id)
	if err != nil {
		return nil
	}
	return &id
}

// campaignForDraft is the org campaign the contact most recently replied to, else most recently mailed.
func campaignForDraft(ctx context.Context, tx pgx.Tx, orgID, contactID uuid.UUID) *uuid.UUID {
	var id uuid.UUID
	err := tx.QueryRow(ctx, `
		SELECT p.campaign_id FROM campaign_contact_progress p
		JOIN campaigns c ON c.id = p.campaign_id AND c.organization_id = $1
		WHERE p.contact_id = $2
		ORDER BY p.replied_at DESC NULLS LAST, p.sent_at DESC NULLS LAST
		LIMIT 1`, orgID, contactID).Scan(&id)
	if err != nil {
		return nil
	}
	return &id
}

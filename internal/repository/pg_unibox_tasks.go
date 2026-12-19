package repository

import (
	"context"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/models"
)

// Acquire all conversation locks in the same order, in a statement before reading
// the state they protect. A later statement sees the previous writer's commit.
func lockUniboxThreads(ctx context.Context, tx pgx.Tx, scope string, args ...any) error {
	_, err := tx.Exec(ctx, `
		SELECT pg_advisory_xact_lock(lock_id) FROM (
			SELECT DISTINCT hashtextextended('unibox:' || u.organization_id::text || ':' || u.thread_id, 0) AS lock_id
			FROM (`+scope+`) AS u(organization_id, thread_id)
			WHERE u.organization_id IS NOT NULL AND u.thread_id <> ''
			ORDER BY 1
		) locks`, args...)
	return err
}

func lockUniboxThread(ctx context.Context, tx pgx.Tx, orgID uuid.UUID, threadID string) error {
	return lockUniboxThreads(ctx, tx, "SELECT $1::uuid, $2::text", orgID, threadID)
}

// A confirmed Unibox reply counts before its Sent copy syncs. A scheduled,
// cancelled or failed send leaves the incoming message waiting for an answer.
func confirmedReplySQL(thread, since, mailboxScope string) string {
	return fmt.Sprintf(`EXISTS (
		SELECT 1 FROM email_tasks et JOIN tasks d ON d.id = et.task_id
		JOIN email_accounts sender ON sender.id = d.email_account_id
		WHERE sender.organization_id = $1 AND et.thread_id = %[1]s
		  AND et.thread_id <> '' AND d.send_result_state = 'sent'
		  AND COALESCE(d.confirmed_sent_at, d.completed_at, d.created_at) >= %[2]s%[3]s
	)`, thread, since, mailboxScope)
}

// Both a confirmed Unibox reply and a newly synced Sent copy can complete a task.
// Historical mail must leave later replies, manual work and due reminders alone.
var clearSentTasksSQL = fmt.Sprintf(`
	DELETE FROM unibox_thread_labels l USING categories c, sent s
	WHERE l.organization_id = s.organization_id AND l.thread_id = s.thread_id
	  AND c.organization_id = l.organization_id AND c.id = l.category_id
	  AND `+taskLabelSQL+`
	  AND (l.user_id IS NULL OR l.created_at <= s.sent_at)
	  AND (lower(c.title) <> 'follow up' OR s.sent_at > NOW() - INTERVAL '%d days')
	  AND (lower(c.title) <> 'gone quiet' OR s.sent_at > NOW() - INTERVAL '%d days')
	  AND NOT EXISTS (
		SELECT 1 FROM unibox_emails m JOIN email_accounts ea ON ea.id = m.email_id
		WHERE ea.organization_id = s.organization_id AND m.thread_id = s.thread_id
		  AND m.folder = 'inbox' AND m.internal_date > s.sent_at
	  )`, models.FollowUpDueDays, models.GoingColdDays)

func (r *uniboxRepository) ClearTasksForReply(ctx context.Context, taskID uuid.UUID, sentAt time.Time) (*models.UniboxThreadRef, error) {
	var confirmed *time.Time
	if !sentAt.IsZero() {
		confirmed = &sentAt
	}
	tx, err := beginResultTx(ctx, r.db)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)

	var thread models.UniboxThreadRef
	var effective time.Time
	err = tx.QueryRow(ctx, `
		SELECT ea.organization_id, t.email_account_id, et.thread_id,
			COALESCE(t.confirmed_sent_at, $2::timestamptz, t.completed_at, t.created_at)
		FROM tasks t JOIN email_tasks et ON et.task_id = t.id
		JOIN email_accounts ea ON ea.id = t.email_account_id
		WHERE t.id = $1 AND t.task_type = 'email' AND et.thread_id <> '' AND ea.organization_id IS NOT NULL`, taskID, confirmed).
		Scan(&thread.OrganizationID, &thread.EmailAccountID, &thread.ThreadID, &effective)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if err := lockUniboxThread(ctx, tx, thread.OrganizationID, thread.ThreadID); err != nil {
		return nil, err
	}
	if _, err := tx.Exec(ctx, `WITH sent AS (
		SELECT $1::uuid AS organization_id, $2::text AS thread_id, $3::timestamptz AS sent_at
	)`+clearSentTasksSQL, thread.OrganizationID, thread.ThreadID, effective); err != nil {
		return nil, err
	}
	return &thread, tx.Commit(ctx)
}

func (r *uniboxRepository) MoveToFolderBulk(ctx context.Context, orgID uuid.UUID, move *models.MoveFolder) ([]models.FiledMessage, []models.UniboxThreadRef, error) {
	if len(move.EmailIDs) == 0 && len(move.ThreadIDs) == 0 {
		return nil, nil, nil
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return nil, nil, err
	}
	defer tx.Rollback(ctx)

	const selected = `
		FROM unibox_emails
		WHERE email_id IN (SELECT id FROM email_accounts WHERE organization_id = $1)
		  AND (id = ANY($2::uuid[]) OR (thread_id <> '' AND thread_id = ANY($3::text[]))
		    OR (thread_id = '' AND id::text = ANY($3::text[])))`
	if move.Folder == models.FolderArchive {
		if err := lockUniboxThreads(ctx, tx, "SELECT $1::uuid, thread_id "+selected, orgID, move.EmailIDs, move.ThreadIDs); err != nil {
			return nil, nil, err
		}
	}

	// Lock in a stable order and read the actual previous folder under that
	// lock. Repeated filings may need another provider relay but no new event.
	rows, err := tx.Query(ctx, `
		WITH selected AS (
			SELECT id, folder `+selected+`
			ORDER BY id FOR UPDATE
		)
		UPDATE unibox_emails m SET folder = $4, updated_at = NOW()
		FROM selected s WHERE m.id = s.id
		RETURNING m.id, s.folder <> $4`, orgID, move.EmailIDs, move.ThreadIDs, move.Folder)
	if err != nil {
		return nil, nil, err
	}
	filed, err := pgx.CollectRows(rows, pgx.RowToStructByPos[models.FiledMessage])
	if err != nil {
		return nil, nil, err
	}
	var archived []models.UniboxThreadRef
	if move.Folder == models.FolderArchive {
		var moved []uuid.UUID
		for _, row := range filed {
			if row.Moved {
				moved = append(moved, row.ID)
			}
		}
		archived, err = clearArchivedTasks(ctx, tx, moved)
		if err != nil {
			return nil, nil, err
		}
	}
	return filed, archived, tx.Commit(ctx)
}

// A partial filing that leaves another message in Inbox keeps its tasks.
// Newly archived conversations are returned once, including label-free ones.
func clearArchivedTasks(ctx context.Context, tx pgx.Tx, moved []uuid.UUID) ([]models.UniboxThreadRef, error) {
	if len(moved) == 0 {
		return nil, nil
	}
	rows, err := tx.Query(ctx, `
		WITH archived AS (
			SELECT DISTINCT ON (ea.organization_id, COALESCE(NULLIF(m.thread_id, ''), m.id::text))
				ea.organization_id, m.email_id, COALESCE(NULLIF(m.thread_id, ''), m.id::text) AS thread_id
			FROM unibox_emails m JOIN email_accounts ea ON ea.id = m.email_id
			WHERE m.id = ANY($1) AND m.folder = 'archive' AND ea.organization_id IS NOT NULL
			  AND (m.thread_id = '' OR NOT EXISTS (
				SELECT 1 FROM unibox_emails other JOIN email_accounts oa ON oa.id = other.email_id
				WHERE oa.organization_id = ea.organization_id AND other.thread_id = m.thread_id AND other.folder = 'inbox'
			  ))
			ORDER BY ea.organization_id, COALESCE(NULLIF(m.thread_id, ''), m.id::text), m.internal_date DESC, m.id DESC
		), cleared AS (
			DELETE FROM unibox_thread_labels l USING categories c, archived a
			WHERE l.organization_id = a.organization_id AND l.thread_id = a.thread_id
			  AND c.organization_id = l.organization_id AND c.id = l.category_id AND `+taskLabelSQL+`
		)
		SELECT organization_id, email_id, thread_id FROM archived`, moved)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[models.UniboxThreadRef])
}

package repository

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/errx"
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
	  AND ((l.user_id IS NULL AND NOT l.explicitly_applied) OR l.created_at <= s.sent_at)
	  AND (s.provider_mailbox IS NULL OR NOT EXISTS (
		SELECT 1 FROM unibox_emails m JOIN email_accounts ea ON ea.id = m.email_id
		WHERE ea.organization_id = s.organization_id AND m.thread_id = s.thread_id
		  AND m.email_id <> s.provider_mailbox
	  ))
	  AND (lower(c.title) <> 'follow up' OR s.sent_at > NOW() - INTERVAL '%d days')
	  AND (lower(c.title) <> 'gone quiet' OR s.sent_at > NOW() - INTERVAL '%d days')
	  AND NOT EXISTS (
		SELECT 1 FROM unibox_emails m JOIN email_accounts ea ON ea.id = m.email_id
		WHERE ea.organization_id = s.organization_id AND m.thread_id = s.thread_id
		  AND m.folder = 'inbox' AND m.internal_date > s.sent_at
	  )`, models.FollowUpDueDays, models.GoingColdDays)

// Isolate optional work in savepoints so a label or queue failure cannot drop the Sent copy.
func queueSyncedReply(ctx context.Context, tx pgx.Tx, messageID uuid.UUID) error {
	const source = `WITH sent AS (
		SELECT ea.organization_id, m.email_id AS provider_mailbox, m.thread_id, m.internal_date AS sent_at
		FROM unibox_emails m JOIN email_accounts ea ON ea.id = m.email_id
		WHERE m.id = $1 AND ea.organization_id IS NOT NULL AND NOT m.filed_forward
		  AND EXISTS (SELECT 1 FROM unibox_thread_labels l WHERE l.organization_id = ea.organization_id AND l.thread_id = m.thread_id)
	)`
	err := pgx.BeginFunc(ctx, tx, func(sp pgx.Tx) error {
		_, err := sp.Exec(ctx, source+`
			INSERT INTO unibox_thread_updates (organization_id, email_account_id, thread_id, sent_at, provider_copy)
			SELECT organization_id, provider_mailbox, thread_id, sent_at, true FROM sent`, messageID)
		return err
	})
	if err == nil {
		return nil
	}
	// If the queue is unavailable, the arrival already holds the conversation lock.
	return pgx.BeginFunc(ctx, tx, func(sp pgx.Tx) error {
		_, err := sp.Exec(ctx, source+clearSentTasksSQL, messageID)
		return err
	})
}

// The send transaction owns the receipt and its cleanup intent, never the label deletion.
func (r *uniboxRepository) QueueReplyCleanup(ctx context.Context, taskID uuid.UUID, sentAt time.Time) error {
	var confirmed *time.Time
	if !sentAt.IsZero() {
		confirmed = &sentAt
	}
	_, err := resultDB(ctx, r.db).Exec(ctx, `
		INSERT INTO unibox_thread_updates (id, organization_id, email_account_id, thread_id, sent_at)
		SELECT t.id, ea.organization_id, t.email_account_id, et.thread_id,
			COALESCE(t.confirmed_sent_at, $2::timestamptz, t.completed_at, t.created_at)
		FROM tasks t JOIN email_tasks et ON et.task_id = t.id
		JOIN email_accounts ea ON ea.id = t.email_account_id
		WHERE t.id = $1 AND t.task_type = 'email' AND et.thread_id <> '' AND ea.organization_id IS NOT NULL
		ON CONFLICT (id) DO NOTHING`, taskID, confirmed)
	return err
}

type ThreadRefresh func(context.Context, models.UniboxThreadRef) error

func (r *uniboxRepository) ApplyThreadUpdate(ctx context.Context, id uuid.UUID, refresh ThreadRefresh) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	var thread models.UniboxThreadRef
	var sentAt *time.Time
	var providerMailbox *uuid.UUID
	err = tx.QueryRow(ctx, `
		SELECT u.organization_id, u.email_account_id, u.thread_id, u.sent_at,
			CASE WHEN u.provider_copy THEN u.email_account_id END
		FROM unibox_thread_updates u JOIN email_accounts ea ON ea.id = u.email_account_id
			AND ea.organization_id = u.organization_id
		WHERE u.id = $1 FOR UPDATE OF u`, id).
		Scan(&thread.OrganizationID, &thread.EmailAccountID, &thread.ThreadID, &sentAt, &providerMailbox)
	if errors.Is(err, pgx.ErrNoRows) {
		// A mailbox can leave a workspace while an update is queued.
		if _, err := tx.Exec(ctx, `DELETE FROM unibox_thread_updates WHERE id = $1`, id); err != nil {
			return err
		}
		return tx.Commit(ctx)
	}
	if err != nil {
		return err
	}
	if sentAt != nil {
		if err := lockUniboxThread(ctx, tx, thread.OrganizationID, thread.ThreadID); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `WITH sent AS (
			SELECT $1::uuid AS organization_id, $2::text AS thread_id, $3::timestamptz AS sent_at, $4::uuid AS provider_mailbox
		)`+clearSentTasksSQL, thread.OrganizationID, thread.ThreadID, sentAt, providerMailbox); err != nil {
			return err
		}
		// A failed publish must retry only the refresh, never repeat the label deletion.
		if _, err := tx.Exec(ctx, `UPDATE unibox_thread_updates SET sent_at = NULL WHERE id = $1`, id); err != nil {
			return err
		}
	}
	if err := tx.Commit(ctx); err != nil {
		return err
	}
	if err := refresh(ctx, thread); err != nil {
		return err
	}
	_, err = r.db.Exec(ctx, `DELETE FROM unibox_thread_updates WHERE id = $1 AND sent_at IS NULL`, id)
	return err
}

func (r *uniboxRepository) DrainThreadUpdates(ctx context.Context, refresh ThreadRefresh) error {
	rows, err := r.db.Query(ctx, `
		WITH due AS (
			SELECT id FROM unibox_thread_updates WHERE available_at <= NOW()
			ORDER BY available_at, id LIMIT 100 FOR UPDATE SKIP LOCKED
		)
		UPDATE unibox_thread_updates u SET available_at = NOW() + INTERVAL '1 minute'
		FROM due WHERE u.id = due.id RETURNING u.id`)
	if err != nil {
		return err
	}
	ids, err := pgx.CollectRows(rows, pgx.RowTo[uuid.UUID])
	if err != nil {
		return err
	}
	var failures error
	for _, id := range ids {
		if ctx.Err() != nil {
			return errors.Join(failures, ctx.Err())
		}
		work, cancel := context.WithTimeout(ctx, 5*time.Second)
		err := r.ApplyThreadUpdate(work, id, refresh)
		cancel()
		if err != nil {
			failures = errors.Join(failures, fmt.Errorf("thread update %s: %w", id, err))
		}
	}
	return failures
}

// restoredFolderSQL is where Move to inbox puts a message: our own sent copies and drafts go back to Sent and Drafts.
// Gmail holds one copy of mail sent to oneself, which belongs in Inbox. Rows imported without the SENT label are
// known by their sender once Trash has replaced provider_folder.
func restoredFolderSQL(alias string) string {
	return fmt.Sprintf(`CASE
			WHEN %[1]s.provider_folder = 'drafts' THEN 'drafts'
			WHEN EXISTS (
				SELECT 1 FROM email_accounts own
				WHERE own.id = %[1]s.email_id AND CASE WHEN own.provider <> 'gmail' THEN %[1]s.provider_folder = 'sent' ELSE
					(%[1]s.provider_folder = 'sent' OR 'SENT' = ANY(%[1]s.flags) OR (%[1]s.provider_folder = 'trash' AND %[2]s))
					AND NOT %[3]s END
			) THEN 'sent'
			ELSE 'inbox' END`, alias, namesMailboxSQL(alias+".from_addr"), namesMailboxSQL(alias+".to_addr || "+alias+".cc || "+alias+".bcc"))
}

// namesMailboxSQL is the predicate "this header names the mailbox joined as own", by its address or its From identity.
func namesMailboxSQL(arrayExpr string) string {
	return fmt.Sprintf(`EXISTS (
		SELECT 1 FROM unnest(%s) AS entry(addr) WHERE %s IN (lower(own.email), NULLIF(lower(own.send_as_email), '')))`,
		arrayExpr, bareAddrSQL("entry.addr"))
}

func (r *uniboxRepository) MoveToFolderBulk(ctx context.Context, orgID uuid.UUID, move *models.MoveFolder) ([]models.FiledMessage, error) {
	if len(move.EmailIDs) == 0 && len(move.ThreadIDs) == 0 {
		return nil, nil
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)

	selected := `
		FROM unibox_emails
		WHERE email_id IN (SELECT id FROM email_accounts WHERE organization_id = $1)
		  AND (id = ANY($2::uuid[]) OR ` + conversationKeySQL("unibox_emails", "$3::text[]") + `)`
	if err := lockUniboxThreads(ctx, tx, "SELECT $1::uuid, thread_id "+selected, orgID, move.EmailIDs, move.ThreadIDs); err != nil {
		return nil, err
	}
	if move.Folder == models.FolderArchive {
		// Even filing by message ID can clear labels and fire an event for the whole thread.
		if len(move.AllowedMailboxes) > 0 {
			var denied bool
			err := tx.QueryRow(ctx, `
				WITH targets AS (SELECT id, thread_id `+selected+`)
				SELECT EXISTS (
					SELECT 1 FROM unibox_emails m JOIN email_accounts ea ON ea.id = m.email_id
					WHERE ea.organization_id = $1 AND NOT (m.email_id = ANY($4::uuid[]))
					  AND (m.id IN (SELECT id FROM targets) OR
					       (m.thread_id <> '' AND m.thread_id IN (SELECT thread_id FROM targets)))
				)`, orgID, move.EmailIDs, move.ThreadIDs, move.AllowedMailboxes).Scan(&denied)
			if err != nil {
				return nil, err
			}
			if denied {
				return nil, errx.ErrUniboxArchiveScope
			}
		}
	}

	// Lock in a stable order and read the actual previous folder under that
	// lock. Repeated filings may need another provider relay but no new event.
	rows, err := tx.Query(ctx, `
		WITH selected AS (
			SELECT id, folder, CASE WHEN $4::text = 'inbox' THEN `+restoredFolderSQL("unibox_emails")+` ELSE $4::text END AS target `+selected+`
			ORDER BY id FOR UPDATE
		)
		UPDATE unibox_emails m SET folder = s.target, updated_at = NOW(),
			thread_archived_at = CASE WHEN $4 = 'archive' THEN m.thread_archived_at END,
			-- A Gmail sent copy known only by its place or sender keeps the label from now on.
			flags = CASE WHEN s.target = 'sent' AND NOT ('SENT' = ANY(m.flags))
				AND EXISTS (SELECT 1 FROM email_accounts own WHERE own.id = m.email_id AND own.provider = 'gmail')
				THEN array_append(m.flags, 'SENT') ELSE m.flags END
		FROM selected s WHERE m.id = s.id
		RETURNING m.id, s.folder <> m.folder, s.folder = 'inbox', s.folder = 'trash'`, orgID, move.EmailIDs, move.ThreadIDs, move.Folder)
	if err != nil {
		return nil, err
	}
	filed, err := pgx.CollectRows(rows, pgx.RowToStructByPos[models.FiledMessage])
	if err != nil {
		return nil, err
	}
	if move.Folder == models.FolderArchive {
		if err := recordArchivedThreads(ctx, tx, filed, false); err != nil {
			return nil, err
		}
	}
	return filed, tx.Commit(ctx)
}

// A partial filing that leaves another message in Inbox keeps its tasks.
// Each completed transition queues one event in the same commit, even without labels.
func recordArchivedThreads(ctx context.Context, tx pgx.Tx, filed []models.FiledMessage, providerMove bool) error {
	var moved []uuid.UUID
	fromInbox := []uuid.UUID{}
	for _, row := range filed {
		if row.Moved {
			moved = append(moved, row.ID)
			if row.FromInbox {
				fromInbox = append(fromInbox, row.ID)
			}
		}
	}
	if len(moved) == 0 {
		return nil
	}
	_, err := tx.Exec(ctx, `
		WITH archived AS (
			SELECT DISTINCT ON (ea.organization_id, COALESCE(NULLIF(m.thread_id, ''), m.id::text))
				m.id, ea.organization_id, m.email_id, COALESCE(NULLIF(m.thread_id, ''), m.id::text) AS thread_id
			FROM unibox_emails m JOIN email_accounts ea ON ea.id = m.email_id
			WHERE m.id = ANY($1) AND m.folder = 'archive' AND ea.organization_id IS NOT NULL
			  AND (m.thread_id = '' OR NOT EXISTS (
				SELECT 1 FROM unibox_emails other JOIN email_accounts oa ON oa.id = other.email_id
				WHERE oa.organization_id = ea.organization_id AND other.thread_id = m.thread_id
				  AND (other.folder = 'inbox'
				    OR ($3::boolean AND other.email_id <> m.email_id)
				    OR (NOT (m.id = ANY($2::uuid[])) AND other.folder = 'archive'
				        AND other.thread_archived_at >= m.internal_date))
			  ))
			ORDER BY ea.organization_id, COALESCE(NULLIF(m.thread_id, ''), m.id::text), m.internal_date DESC, m.id DESC
		), marked AS (
			UPDATE unibox_emails m SET thread_archived_at = statement_timestamp()
			FROM archived a WHERE m.id = a.id
			RETURNING a.organization_id, a.email_id, a.thread_id, m.thread_archived_at
		), cleared AS (
			DELETE FROM unibox_thread_labels l USING categories c, archived a
			WHERE l.organization_id = a.organization_id AND l.thread_id = a.thread_id
			  AND c.organization_id = l.organization_id AND c.id = l.category_id AND `+taskLabelSQL+`
		)
		INSERT INTO unibox_archive_queue (organization_id, email_account_id, thread_id, archived_at)
		SELECT organization_id, email_id, thread_id, thread_archived_at FROM marked`, moved, fromInbox, providerMove)
	return err
}

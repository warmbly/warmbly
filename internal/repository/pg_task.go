package repository

import (
	"context"
	"database/sql"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Task represents a task in the system
type Task struct {
	ID             uuid.UUID
	TaskType       string
	EmailAccountID uuid.UUID
	Status         string
	MessageID      string
	// ReplyTo is the address the send's Reply-To header named, empty for none.
	ReplyTo       string
	ScheduledAt   *time.Time
	CompletedAt   *time.Time
	CloudTaskName *string
	CreatedAt     time.Time
	UpdatedAt     time.Time
}

// CampaignTask represents campaign-specific task data
type CampaignTask struct {
	TaskID         uuid.UUID
	CampaignID     *uuid.UUID
	ContactID      *uuid.UUID
	SequenceID     *uuid.UUID
	DispatchIntent CampaignDispatchIntent
}

type CampaignDispatchIntent string

const (
	CampaignDispatchUnverified CampaignDispatchIntent = "unverified"
	CampaignDispatchWakeup     CampaignDispatchIntent = "wakeup"
	CampaignDispatchSend       CampaignDispatchIntent = "send"
)

var ErrCampaignReplayUnverified = errors.New("campaign replay requires verified wakeup intent")

const campaignWakeupReplayPredicate = `ct.dispatch_intent='wakeup' AND ct.campaign_id IS NOT NULL AND ct.contact_id IS NULL AND ct.sequence_id IS NULL`

const campaignReplayTaskPredicate = `d.task_type='campaign' AND t.task_type='campaign' AND t.status='dead_lettered'`

const safeDLQCampaignPass = campaignReplayTaskPredicate + ` AND EXISTS (SELECT 1 FROM campaign_tasks ct WHERE ct.task_id=t.id AND ` + campaignWakeupReplayPredicate + `)`

// WarmupTask represents warmup-specific task data
type WarmupTask struct {
	TaskID          uuid.UUID
	TargetAccountID *uuid.UUID
	ParentTaskID    *uuid.UUID
}

// EmailTask represents email-specific task data
type EmailTask struct {
	AutomaticReply *AutomaticReplyClaim `json:"-"`
	TaskID         uuid.UUID
	To             []string
	CC             []string
	BCC            []string
	InReplyTo      []string
	Subject        string
	Body           string
	BodyHTML       string
	BodyPlain      string
	ThreadID       *string
	SendMode       string
	Encrypted      bool
	// Tracked records that this send carries an open pixel and click tickets,
	// which only happens when the sending mailbox opted in.
	Tracked bool
	// ForwardedHTML and ForwardedPlain are the message a forward carries,
	// appended after the body and signature when the send goes out.
	ForwardedHTML  string
	ForwardedPlain string
	// ForwardThreadID is the Unibox conversation a forward was sent from. Its
	// sent copy is filed there; ThreadID stays nil so it goes out as no reply.
	ForwardThreadID *string
	// QuotedHTML and QuotedPlain are the message a reply quotes, appended after
	// the body and signature. Kept apart from Forwarded*, which exempts a send from suppression.
	QuotedHTML  string
	QuotedPlain string
	// AttachmentIDs are the organization's unibox_attachments this send carries.
	AttachmentIDs []uuid.UUID
}

// TaskFailure represents a task failure record
type TaskFailure struct {
	TaskID  uuid.UUID
	Title   string
	Message string
}

// ScheduledEmailItem is the join shape returned by
// ListScheduledInOrg — task + email_task + sender mailbox columns,
// shaped for the dashboard's "Scheduled" view.
type ScheduledEmailItem struct {
	TaskID      uuid.UUID
	ScheduledAt time.Time
	CreatedAt   time.Time

	AccountID    uuid.UUID
	AccountEmail string
	AccountName  string

	To       []string
	CC       []string
	BCC      []string
	Subject  string
	Body     string
	BodyHTML string

	ThreadID *string
}

// TaskRepository defines methods for task data access
type TaskRepository interface {
	// Create operations
	CreateTask(ctx context.Context, task *Task) error
	CreateCampaignTask(ctx context.Context, campaignTask *CampaignTask) error
	CreateWarmupTask(ctx context.Context, warmupTask *WarmupTask) error
	CreateEmailTask(ctx context.Context, emailTask *EmailTask) error

	// Read operations
	GetTask(ctx context.Context, taskID uuid.UUID) (*Task, error)
	GetTaskByMessageID(ctx context.Context, messageID string) (*Task, error)
	GetCampaignTask(ctx context.Context, taskID uuid.UUID) (*CampaignTask, error)
	// Direct-mail engagement. Both are no-ops for a task that is not a tracked
	// direct send, so the tracking consumer can call them without first working
	// out which kind of send it is looking at.
	MarkDirectOpened(ctx context.Context, taskID uuid.UUID, at time.Time, machine bool) (bool, error)
	MarkDirectClicked(ctx context.Context, taskID uuid.UUID, at time.Time) (bool, error)
	GetWarmupTask(ctx context.Context, taskID uuid.UUID) (*WarmupTask, error)
	GetEmailTask(ctx context.Context, taskID uuid.UUID) (*EmailTask, error)

	// Scheduling queries (CRITICAL for "next best time" calculation)
	CountEmailsSentToday(ctx context.Context, accountID uuid.UUID) (int, error)
	GetLastEmailTime(ctx context.Context, accountID uuid.UUID) (*time.Time, error)
	// LastOtherDispatchAt excludes the current task and its own mailbox claim when checking spacing.
	LastOtherDispatchAt(ctx context.Context, accountID, taskID uuid.UUID) (*time.Time, error)
	// GetLastEmailTimes is GetLastEmailTime for a pool in one read (every
	// dispatched task type, as the min-gap clock counts them).
	GetLastEmailTimes(ctx context.Context, accountIDs []uuid.UUID) (map[uuid.UUID]time.Time, error)
	// GetLastSendTimes is the batch form, for rotation across a campaign's
	// whole sender pool. Accounts that have never sent are absent from the map.
	GetLastSendTimes(ctx context.Context, accountIDs []uuid.UUID, taskType string) (map[uuid.UUID]time.Time, error)
	GetBookedSendsForAccount(ctx context.Context, accountID uuid.UUID, around time.Time) ([]Task, error)
	// ClaimDueTaskIDs leases pending tasks whose slot has arrived, oldest first,
	// capped at limit. Drives the in-process (TASKS_PROVIDER=local) dispatcher,
	// which fires each claimed task by id. The returned claim is the lease's end,
	// and identifies the claim when it is recorded or released.
	ClaimDueTaskIDs(ctx context.Context, limit int, lease time.Duration) ([]uuid.UUID, time.Time, error)
	RecordDispatchAttempt(ctx context.Context, taskID uuid.UUID, claim time.Time, failed bool, retryAt time.Time) error
	ReleaseDispatchClaims(ctx context.Context, taskIDs []uuid.UUID, claim time.Time) error
	ListOverdueWarmupDispatches(ctx context.Context, now time.Time) ([]MailboxLoadingIncident, error)

	// Update operations
	UpdateTaskStatus(ctx context.Context, taskID uuid.UUID, status string) error
	// CancelOverduePendingTasks marks pending tasks of the given type whose
	// scheduled_at is more than `overdue` in the past as cancelled. A pending
	// task that far past its slot means the Cloud Tasks callback was lost
	// (queue wipe, emulator restart, dropped retry); cancelling unblocks the
	// reconcilers' "no pending task" checks so the chain re-seeds. A late
	// callback for a cancelled row is a no-op (handlers require 'pending').
	CancelOverduePendingTasks(ctx context.Context, taskType string, overdue time.Duration) (int64, error)
	UpdateTaskScheduledAt(ctx context.Context, taskID uuid.UUID, scheduledAt time.Time, cloudTaskName string) error
	RecordTaskFailure(ctx context.Context, taskID uuid.UUID, title, message string) error

	// Count only campaign tasks completed today (excludes warmup)
	CountCampaignEmailsSentToday(ctx context.Context, accountID uuid.UUID) (int, error)
	// CountCampaignSendsTodayBySender is one campaign's sends today, by the
	// mailbox they went out from. A mailbox's daily budget is shared by every
	// campaign it is on, so a plan has to know which campaign spent it.
	CountCampaignSendsTodayBySender(ctx context.Context, campaignID uuid.UUID) (map[uuid.UUID]int, error)
	// CountCampaignEmailsSentTodayByAccounts is CountCampaignEmailsSentToday
	// for a whole pool in one read; an id with no sends is absent.
	CountCampaignEmailsSentTodayByAccounts(ctx context.Context, accountIDs []uuid.UUID) (map[uuid.UUID]int, error)
	// CampaignSendsPerDayByAccounts is each mailbox's average campaign sends
	// per day over the last `days` whole days; an id with none is absent.
	CampaignSendsPerDayByAccounts(ctx context.Context, accountIDs []uuid.UUID, days int) (map[uuid.UUID]float64, error)
	// CountWarmupEmailsSentBetween counts completed warmup sends in [start, end), the mailbox's local day.
	CountWarmupEmailsSentBetween(ctx context.Context, accountID uuid.UUID, start, end time.Time) (int, error)

	// Create user-initiated email task (transactional)
	CreateEmailTaskFull(ctx context.Context, task *Task, emailTask *EmailTask) error

	// Delete operations
	DeleteTask(ctx context.Context, taskID uuid.UUID) error

	// Task locking
	CreateTaskWithLock(ctx context.Context, task *Task, campaignTask *CampaignTask) (bool, error)
	CreateCampaignReplayTask(ctx context.Context, task *Task, campaignTask *CampaignTask, sourceTaskID uuid.UUID) (bool, error)
	CreateWarmupTaskWithLock(ctx context.Context, task *Task, warmupTask *WarmupTask) (bool, error)
	// DirectPendingWarmupTask points a mailbox's pending warmup task at one
	// partner and pulls it forward. Returns false when there is no pending task
	// or it is already due sooner, so a reply-back can only ever make a mailbox
	// answer earlier, never delay work it had already planned.
	DirectPendingWarmupTask(ctx context.Context, accountID, targetAccountID uuid.UUID, at time.Time) (bool, error)
	UpdateTaskStatusWithLock(ctx context.Context, taskID uuid.UUID, status string) error
	// CompleteSendTask marks a handed-off send completed unless its send was
	// released meanwhile, and reports whether it was released.
	CompleteSendTask(ctx context.Context, taskID uuid.UUID) (released bool, err error)
	UpdateTaskMessageID(ctx context.Context, taskID uuid.UUID, messageID string) error
	UpdateTaskThreadID(ctx context.Context, taskID uuid.UUID, threadID string) error
	// UpdateTaskEmailAccount repoints a task at the mailbox it is actually
	// sending from. A campaign task is created before its mailbox is known, so
	// the send path stamps the rotation's real pick before dispatching.
	UpdateTaskEmailAccount(ctx context.Context, taskID, accountID uuid.UUID) error
	// UpdateTaskReplyTo records the Reply-To a send is about to carry.
	UpdateTaskReplyTo(ctx context.Context, taskID uuid.UUID, replyTo string) error

	// Update campaign task with contact/sequence IDs (for tracking)
	UpdateCampaignTaskTracking(ctx context.Context, taskID, contactID, sequenceID uuid.UUID) error
	// UpdateCampaignTaskSubject records the subject a campaign send carries,
	// which is what a follow-up threads on. Blank records nothing.
	UpdateCampaignTaskSubject(ctx context.Context, taskID uuid.UUID, subject string) error

	// ListScheduledInOrg returns every pending email task scheduled
	// from the organization's mailboxes, ordered by next-to-fire. Used
	// by the unibox "Scheduled" view.
	// accountIDs, when non-empty, narrows every scheduled read and the cancel
	// to those mailboxes (an API key's allowlist).
	ListScheduledInOrg(ctx context.Context, orgID uuid.UUID, accountIDs []uuid.UUID, limit int) ([]ScheduledEmailItem, error)
	// ListScheduledInOrgByThread is the same query scoped to a
	// single email thread. ThreadView uses it to render queued sends
	// inline alongside already-sent messages so the user can see (and
	// cancel) what's about to fire on the conversation they're
	// reading.
	ListScheduledInOrgByThread(ctx context.Context, orgID uuid.UUID, threadID string, accountIDs []uuid.UUID, limit int) ([]ScheduledEmailItem, error)
	// CountScheduledInOrg returns the number of pending email tasks
	// currently scheduled (regardless of fire time). Used for the
	// scope-rail counter and the pending-send cap.
	CountScheduledInOrg(ctx context.Context, orgID uuid.UUID) (int64, error)
	// CancelScheduledInOrg cancels an email task sending from one of the
	// organization's mailboxes, only while it is still pending, and returns its
	// Cloud Task name for a best-effort queue cleanup.
	CancelScheduledInOrg(ctx context.Context, taskID, orgID uuid.UUID, accountIDs []uuid.UUID) (cloudTaskName *string, outcome ScheduledCancelOutcome, err error)
	// ClaimPendingTask moves a task from pending to active and reports whether
	// this caller made that move; nothing else may then cancel or claim it.
	ClaimPendingTask(ctx context.Context, taskID uuid.UUID) (bool, error)
	// ProviderThreadForMailbox returns the provider thread the mailbox itself
	// holds for a unibox conversation, or "" when it holds none.
	ProviderThreadForMailbox(ctx context.Context, emailAccountID uuid.UUID, threadID string) (string, error)
}

type taskRepository struct {
	db *pgxpool.Pool
}

// NewTaskRepository creates a new task repository
func NewTaskRepository(db *pgxpool.Pool) TaskRepository {
	return &taskRepository{db: db}
}

// CreateTask creates a new task
func (r *taskRepository) CreateTask(ctx context.Context, task *Task) error {
	query := `
		INSERT INTO tasks (id, task_type, email_account_id, status, message_id, scheduled_at, created_at, updated_at)
		VALUES ($1, $2, $3, $4, $5, $6, NOW(), NOW())
	`

	_, err := r.db.Exec(ctx, query,
		task.ID,
		task.TaskType,
		task.EmailAccountID,
		task.Status,
		task.MessageID,
		task.ScheduledAt,
	)

	return err
}

// CreateCampaignTask creates campaign-specific task data
func (r *taskRepository) CreateCampaignTask(ctx context.Context, campaignTask *CampaignTask) error {
	query := `
		INSERT INTO campaign_tasks (task_id, campaign_id, contact_id, sequence_id)
		VALUES ($1, $2, $3, $4)
	`

	_, err := r.db.Exec(ctx, query,
		campaignTask.TaskID,
		campaignTask.CampaignID,
		campaignTask.ContactID,
		campaignTask.SequenceID,
	)

	return err
}

// CreateWarmupTask creates warmup-specific task data
func (r *taskRepository) CreateWarmupTask(ctx context.Context, warmupTask *WarmupTask) error {
	query := `
		INSERT INTO warmup_tasks (task_id, target_account_id)
		VALUES ($1, $2)
	`

	_, err := r.db.Exec(ctx, query,
		warmupTask.TaskID,
		warmupTask.TargetAccountID,
	)

	return err
}

// CreateEmailTask creates email-specific task data
func (r *taskRepository) CreateEmailTask(ctx context.Context, emailTask *EmailTask) error {
	query := `
		INSERT INTO email_tasks (task_id, to_addrs, cc, bcc, in_reply_to, subject, body, body_html, body_plain, thread_id, send_mode, encrypted, tracked, forwarded_html, forwarded_plain, forward_thread_id, quoted_html, quoted_plain, attachment_ids)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, COALESCE($19::uuid[], '{}'))
	`

	sendMode := emailTask.SendMode
	if sendMode == "" {
		sendMode = "instant"
	}

	_, err := r.db.Exec(ctx, query,
		emailTask.TaskID,
		emailTask.To,
		emailTask.CC,
		emailTask.BCC,
		emailTask.InReplyTo,
		emailTask.Subject,
		emailTask.Body,
		emailTask.BodyHTML,
		emailTask.BodyPlain,
		emailTask.ThreadID,
		sendMode,
		emailTask.Encrypted,
		emailTask.Tracked,
		emailTask.ForwardedHTML,
		emailTask.ForwardedPlain,
		emailTask.ForwardThreadID,
		emailTask.QuotedHTML,
		emailTask.QuotedPlain,
		emailTask.AttachmentIDs,
	)

	return err
}

// GetTask retrieves a task by ID
func (r *taskRepository) GetTask(ctx context.Context, taskID uuid.UUID) (*Task, error) {
	query := `
		SELECT id, task_type, email_account_id, status, message_id,
		       scheduled_at, completed_at, cloud_task_name, created_at, updated_at
		FROM tasks
		WHERE id = $1
	`

	task := &Task{}
	err := resultDB(ctx, r.db).QueryRow(ctx, query, taskID).Scan(
		&task.ID,
		&task.TaskType,
		&task.EmailAccountID,
		&task.Status,
		&task.MessageID,
		&task.ScheduledAt,
		&task.CompletedAt,
		&task.CloudTaskName,
		&task.CreatedAt,
		&task.UpdatedAt,
	)

	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}

	return task, err
}

// GetTaskByMessageID retrieves the latest task by RFC Message-ID. Probes both
// bracket forms: the stamp stores "<id@host>", an inbound In-Reply-To may not.
func (r *taskRepository) GetTaskByMessageID(ctx context.Context, messageID string) (*Task, error) {
	bare := strings.Trim(strings.TrimSpace(messageID), "<>")
	if bare == "" {
		return nil, nil
	}
	query := `
		SELECT id, task_type, email_account_id, status, message_id, reply_to,
		       scheduled_at, completed_at, cloud_task_name, created_at, updated_at
		FROM tasks
		WHERE message_id = $1 OR message_id = $2
		ORDER BY created_at DESC
		LIMIT 1
	`

	task := &Task{}
	err := r.db.QueryRow(ctx, query, bare, "<"+bare+">").Scan(
		&task.ID,
		&task.TaskType,
		&task.EmailAccountID,
		&task.Status,
		&task.MessageID,
		&task.ReplyTo,
		&task.ScheduledAt,
		&task.CompletedAt,
		&task.CloudTaskName,
		&task.CreatedAt,
		&task.UpdatedAt,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return task, err
}

// GetCampaignTask retrieves campaign task data
func (r *taskRepository) GetCampaignTask(ctx context.Context, taskID uuid.UUID) (*CampaignTask, error) {
	query := `
		SELECT task_id, campaign_id, contact_id, sequence_id, dispatch_intent
		FROM campaign_tasks
		WHERE task_id = $1
	`

	campaignTask := &CampaignTask{}
	err := resultDB(ctx, r.db).QueryRow(ctx, query, taskID).Scan(
		&campaignTask.TaskID,
		&campaignTask.CampaignID,
		&campaignTask.ContactID,
		&campaignTask.SequenceID,
		&campaignTask.DispatchIntent,
	)

	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}

	return campaignTask, err
}

// GetWarmupTask retrieves warmup task data
func (r *taskRepository) GetWarmupTask(ctx context.Context, taskID uuid.UUID) (*WarmupTask, error) {
	query := `
		SELECT task_id, target_account_id, parent_task_id
		FROM warmup_tasks
		WHERE task_id = $1
	`

	warmupTask := &WarmupTask{}
	err := r.db.QueryRow(ctx, query, taskID).Scan(
		&warmupTask.TaskID,
		&warmupTask.TargetAccountID,
		&warmupTask.ParentTaskID,
	)

	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}

	return warmupTask, err
}

// GetEmailTask retrieves email task data
func (r *taskRepository) GetEmailTask(ctx context.Context, taskID uuid.UUID) (*EmailTask, error) {
	query := `
		SELECT task_id, to_addrs, cc, bcc, in_reply_to, subject, body, body_html, body_plain, thread_id, send_mode, encrypted,
		       tracked, forwarded_html, forwarded_plain, quoted_html, quoted_plain, attachment_ids
		FROM email_tasks
		WHERE task_id = $1
	`

	emailTask := &EmailTask{}
	err := r.db.QueryRow(ctx, query, taskID).Scan(
		&emailTask.TaskID,
		&emailTask.To,
		&emailTask.CC,
		&emailTask.BCC,
		&emailTask.InReplyTo,
		&emailTask.Subject,
		&emailTask.Body,
		&emailTask.BodyHTML,
		&emailTask.BodyPlain,
		&emailTask.ThreadID,
		&emailTask.SendMode,
		&emailTask.Encrypted,
		&emailTask.Tracked,
		&emailTask.ForwardedHTML,
		&emailTask.ForwardedPlain,
		&emailTask.QuotedHTML,
		&emailTask.QuotedPlain,
		&emailTask.AttachmentIDs,
	)

	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}

	return emailTask, err
}

// taskDispatchedEmail is the WHERE fragment for "this completed task put an
// email on the wire", for every query that counts or times a mailbox's sends
// (alias t). Only campaign tasks need it: a campaign is one self-perpetuating
// task, and its wake-ups complete without sending (a deferral, an auto-pause,
// an action step), so status alone charged each of them to the mailbox's daily
// budget and reset its min-gap clock (issue #306). A campaign send is the task
// holding a step's reservation, or one the worker answered with a Message-ID.
const taskDispatchedEmail = `(t.task_type <> 'campaign' OR t.message_id <> '' OR EXISTS (
		SELECT 1 FROM campaign_contact_progress ccp WHERE ccp.dispatch_task_id = t.id))`

const taskConsumesSendBudget = `(t.status='completed' OR (t.campaign_send_isolated_at IS NOT NULL AND t.send_released_at IS NULL))`

func completedSendTaskSQL(alias string) string {
	return "(" + alias + ".status='completed' OR (" + alias + ".campaign_send_isolated_at IS NOT NULL AND " + alias + ".send_result_state='sent' AND " + alias + ".send_result_applied_at IS NOT NULL))"
}

const campaignSendToday = taskConsumesSendBudget + ` AND t.task_type = 'campaign'
	AND t.completed_at >= (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::date::timestamp AT TIME ZONE 'UTC'
	AND t.completed_at < ((CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::date + 1)::timestamp AT TIME ZONE 'UTC'
	AND ` + taskDispatchedEmail

// CountCampaignEmailsSentToday counts the campaign emails a mailbox dispatched
// today (excludes warmup, and the campaign chain's own wake-ups). Placement
// test probes count too: they are cold mail from the same daily budget.
func (r *taskRepository) CountCampaignEmailsSentToday(ctx context.Context, accountID uuid.UUID) (int, error) {
	// Two counts so the campaign half keeps its partial index; the probe half
	// is a range on (email_account_id, completed_at).
	query := `
		SELECT (
			SELECT COUNT(*)
			FROM tasks t
			WHERE t.email_account_id = $1
			  AND ` + campaignSendToday + `
		) + (` + placementSentTodaySQL + ` AND t.email_account_id = $1)
	`

	var count int
	err := r.db.QueryRow(ctx, query, accountID).Scan(&count)
	return count, err
}

const lastEmailTimesSQL = `
	SELECT m.id, GREATEST(t.completed_at, ea.send_claimed_at)
	FROM unnest($1::uuid[]) AS m(id)
	LEFT JOIN LATERAL (
		SELECT t.completed_at FROM tasks t
		WHERE t.email_account_id = m.id AND t.status = 'completed'
		  AND t.completed_at IS NOT NULL AND ` + taskDispatchedEmail + `
		ORDER BY t.completed_at DESC LIMIT 1
	) t ON true
	LEFT JOIN email_accounts ea ON ea.id = m.id
	WHERE t.completed_at IS NOT NULL OR ea.send_claimed_at IS NOT NULL
`

// GetLastEmailTimes is the min-gap clock for a whole pool in one query.
func (r *taskRepository) GetLastEmailTimes(ctx context.Context, accountIDs []uuid.UUID) (map[uuid.UUID]time.Time, error) {
	out := make(map[uuid.UUID]time.Time, len(accountIDs))
	if len(accountIDs) == 0 {
		return out, nil
	}
	rows, err := r.db.Query(ctx, lastEmailTimesSQL, accountIDs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var at time.Time
		if err := rows.Scan(&id, &at); err != nil {
			return nil, err
		}
		out[id] = at
	}
	return out, rows.Err()
}

// CountCampaignEmailsSentTodayByAccounts is the per-mailbox ledger for a pool
// in one query, so a plan over a large workspace does not ask once per mailbox.
func (r *taskRepository) CountCampaignEmailsSentTodayByAccounts(ctx context.Context, accountIDs []uuid.UUID) (map[uuid.UUID]int, error) {
	out := make(map[uuid.UUID]int, len(accountIDs))
	if len(accountIDs) == 0 {
		return out, nil
	}
	query := `
		SELECT t.email_account_id, COUNT(*)
		FROM tasks t
		WHERE t.email_account_id = ANY($1)
		  AND ` + campaignSendToday + `
		GROUP BY t.email_account_id
		UNION ALL
		SELECT t.email_account_id, COUNT(*)
		FROM tasks t
		WHERE t.email_account_id = ANY($1)
		  AND ` + placementSendToday + `
		GROUP BY t.email_account_id
	`
	rows, err := r.db.Query(ctx, query, accountIDs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var n int
		if err := rows.Scan(&id, &n); err != nil {
			return nil, err
		}
		out[id] += n
	}
	return out, rows.Err()
}

// CampaignSendsPerDayByAccounts averages the same ledger as
// CountCampaignEmailsSentTodayByAccounts over whole days before today.
func (r *taskRepository) CampaignSendsPerDayByAccounts(ctx context.Context, accountIDs []uuid.UUID, days int) (map[uuid.UUID]float64, error) {
	out := make(map[uuid.UUID]float64, len(accountIDs))
	if len(accountIDs) == 0 || days <= 0 {
		return out, nil
	}
	query := `
		SELECT t.email_account_id, COUNT(*)
		FROM tasks t
		WHERE t.email_account_id = ANY($1)
		  AND t.status = 'completed'
		  AND t.task_type = 'campaign'
		  AND t.completed_at >= CURRENT_DATE - $2::int
		  AND t.completed_at < CURRENT_DATE
		  AND ` + taskDispatchedEmail + `
		GROUP BY t.email_account_id
	`
	rows, err := r.db.Query(ctx, query, accountIDs, days)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var n int
		if err := rows.Scan(&id, &n); err != nil {
			return nil, err
		}
		out[id] = float64(n) / float64(days)
	}
	return out, rows.Err()
}

// Queued placement probes hold today's UTC capacity until they send or cancel.
const placementSendToday = `t.task_type = 'placement'
	 AND ((t.status = 'completed'
	   AND t.completed_at >= (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::date::timestamp AT TIME ZONE 'UTC'
	   AND t.completed_at < ((CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::date + 1)::timestamp AT TIME ZONE 'UTC')
	 OR (t.status IN ('pending', 'active') AND t.scheduled_at < (((NOW() AT TIME ZONE 'UTC')::date + 1)::timestamp AT TIME ZONE 'UTC')))`

const placementSentTodaySQL = `SELECT COUNT(*) FROM tasks t WHERE ` + placementSendToday

// CountCampaignSendsTodayBySender is CountCampaignEmailsSentToday for one
// campaign, split by mailbox. Same ledger and the same day boundary, so the
// two agree on what a mailbox has spent.
func (r *taskRepository) CountCampaignSendsTodayBySender(ctx context.Context, campaignID uuid.UUID) (map[uuid.UUID]int, error) {
	query := `
		SELECT t.email_account_id, COUNT(*)
		FROM tasks t
		JOIN campaign_tasks ct ON ct.task_id = t.id
		WHERE ct.campaign_id = $1
		  AND ` + campaignSendToday + `
		GROUP BY t.email_account_id
	`
	rows, err := r.db.Query(ctx, query, campaignID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[uuid.UUID]int{}
	for rows.Next() {
		var id uuid.UUID
		var n int
		if err := rows.Scan(&id, &n); err != nil {
			return nil, err
		}
		out[id] = n
	}
	return out, rows.Err()
}

// CreateEmailTaskFull creates a task and email task entry in a single transaction
func (r *taskRepository) CreateEmailTaskFull(ctx context.Context, task *Task, emailTask *EmailTask) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	if emailTask.AutomaticReply != nil {
		if err := claimAutomaticReply(ctx, tx, task, emailTask); err != nil {
			return err
		}
	}

	// Create task
	taskQuery := `
		INSERT INTO tasks (id, task_type, email_account_id, status, message_id, scheduled_at, created_at, updated_at)
		VALUES ($1, $2, $3, $4, $5, $6, NOW(), NOW())
	`
	_, err = tx.Exec(ctx, taskQuery, task.ID, task.TaskType, task.EmailAccountID, task.Status, task.MessageID, task.ScheduledAt)
	if err != nil {
		return err
	}

	// Create email task
	sendMode := emailTask.SendMode
	if sendMode == "" {
		sendMode = "instant"
	}

	etQuery := `
		INSERT INTO email_tasks (task_id, to_addrs, cc, bcc, in_reply_to, subject, body, body_html, body_plain, thread_id, send_mode, encrypted, tracked, forwarded_html, forwarded_plain, forward_thread_id, quoted_html, quoted_plain, attachment_ids)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, COALESCE($19::uuid[], '{}'))
	`
	_, err = tx.Exec(ctx, etQuery,
		emailTask.TaskID,
		emailTask.To,
		emailTask.CC,
		emailTask.BCC,
		emailTask.InReplyTo,
		emailTask.Subject,
		emailTask.Body,
		emailTask.BodyHTML,
		emailTask.BodyPlain,
		emailTask.ThreadID,
		sendMode,
		emailTask.Encrypted,
		emailTask.Tracked,
		emailTask.ForwardedHTML,
		emailTask.ForwardedPlain,
		emailTask.ForwardThreadID,
		emailTask.QuotedHTML,
		emailTask.QuotedPlain,
		emailTask.AttachmentIDs,
	)
	if err != nil {
		return err
	}

	return tx.Commit(ctx)
}

// CountEmailsSentToday counts emails sent today from an account
func (r *taskRepository) CountEmailsSentToday(ctx context.Context, accountID uuid.UUID) (int, error) {
	query := `
		SELECT COUNT(*)
		FROM tasks t
		WHERE t.email_account_id = $1
		  AND t.status = 'completed'
		  AND t.completed_at >= CURRENT_DATE::timestamptz
		  AND t.completed_at < (CURRENT_DATE + 1)::timestamptz
		  AND ` + taskDispatchedEmail + `
	`

	var count int
	err := r.db.QueryRow(ctx, query, accountID).Scan(&count)
	return count, err
}

func (r *taskRepository) CountWarmupEmailsSentBetween(ctx context.Context, accountID uuid.UUID, start, end time.Time) (int, error) {
	query := `
		SELECT COUNT(*)
		FROM tasks
		WHERE email_account_id = $1
		  AND status = 'completed'
		  AND task_type = 'warmup'
		  AND completed_at >= $2
		  AND completed_at < $3
	`

	var count int
	err := r.db.QueryRow(ctx, query, accountID, start, end).Scan(&count)
	return count, err
}

// GetLastEmailTime gets the last email send time for an account. It is the
// min-gap clock, so it reads real sends and campaign sends claimed but not yet
// handed off.
func (r *taskRepository) GetLastEmailTime(ctx context.Context, accountID uuid.UUID) (*time.Time, error) {
	query := `
		SELECT GREATEST(
			(SELECT t.completed_at
			 FROM tasks t
			 WHERE t.email_account_id = $1
			   AND t.status = 'completed'
			   AND t.completed_at IS NOT NULL
			   AND ` + taskDispatchedEmail + `
			 ORDER BY t.completed_at DESC LIMIT 1),
			(SELECT send_claimed_at FROM email_accounts WHERE id = $1))
	`

	var lastTime *time.Time
	err := r.db.QueryRow(ctx, query, accountID).Scan(&lastTime)

	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}

	return lastTime, err
}

// All outbound mail shares the spacing clock, including sends before local midnight.
const lastOtherDispatchSQL = `
	SELECT COALESCE(completed_at, updated_at) FROM tasks
	WHERE email_account_id = $1 AND id <> $2 AND status IN ('active', 'completed')
	  AND task_type IN ('warmup', 'campaign', 'email', 'placement') AND message_id <> ''
	  AND COALESCE(completed_at, updated_at) IS NOT NULL
	ORDER BY COALESCE(completed_at, updated_at) DESC NULLS LAST LIMIT 1`

func (r *taskRepository) LastOtherDispatchAt(ctx context.Context, accountID, taskID uuid.UUID) (*time.Time, error) {
	var last *time.Time
	err := r.db.QueryRow(ctx, `SELECT (`+lastOtherDispatchSQL+`)`, accountID, taskID).Scan(&last)
	return last, err
}

const lastSendTimesSQL = `
	SELECT m.id, t.completed_at
	FROM unnest($1::uuid[]) AS m(id)
	CROSS JOIN LATERAL (
		SELECT t.completed_at FROM tasks t
		WHERE t.email_account_id = m.id
		  AND t.status = 'completed' AND t.task_type = $2::task_type
		  AND t.completed_at IS NOT NULL AND ` + taskDispatchedEmail + `
		ORDER BY t.completed_at DESC LIMIT 1
	) t
`

// GetLastSendTimes returns the most recent completed send per account for a
// task type, in one query.
//
// This is what gives rotation a signal for mailboxes resolved by TAG (or the
// "all active mailboxes" default) rather than picked individually. Those
// mailboxes have no campaign_senders row, so they carry no rotation cursor and
// no last_sent_at — without this, round-robin and least-recently-used would
// both fall through to their tie-breaker and hand every send to the same
// mailbox until it hit its cap, which is the opposite of rotating.
func (r *taskRepository) GetLastSendTimes(ctx context.Context, accountIDs []uuid.UUID, taskType string) (map[uuid.UUID]time.Time, error) {
	out := map[uuid.UUID]time.Time{}
	if len(accountIDs) == 0 {
		return out, nil
	}

	rows, err := r.db.Query(ctx, lastSendTimesSQL, accountIDs, taskType)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	for rows.Next() {
		var id uuid.UUID
		var at time.Time
		if err := rows.Scan(&id, &at); err != nil {
			return nil, err
		}
		out[id] = at
	}
	return out, rows.Err()
}

// GetBookedSendsForAccount returns the pending sends booked on a mailbox within
// a day either side of `around`. A pending campaign task is a chain wake-up,
// not a send: it picks its mailbox again when it fires, so it is left out.
func (r *taskRepository) GetBookedSendsForAccount(ctx context.Context, accountID uuid.UUID, around time.Time) ([]Task, error) {
	query := `
		SELECT id, task_type, email_account_id, status, message_id,
		       scheduled_at, completed_at, cloud_task_name, created_at, updated_at
		FROM tasks
		WHERE email_account_id = $1
		  AND status = 'pending'
		  AND task_type <> 'campaign'
		  AND scheduled_at > $2::timestamptz - INTERVAL '1 day'
		  AND scheduled_at < $2::timestamptz + INTERVAL '1 day'
		ORDER BY scheduled_at ASC
	`

	rows, err := r.db.Query(ctx, query, accountID, around)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var tasks []Task
	for rows.Next() {
		task := Task{}
		err := rows.Scan(
			&task.ID,
			&task.TaskType,
			&task.EmailAccountID,
			&task.Status,
			&task.MessageID,
			&task.ScheduledAt,
			&task.CompletedAt,
			&task.CloudTaskName,
			&task.CreatedAt,
			&task.UpdatedAt,
		)
		if err != nil {
			return nil, err
		}
		tasks = append(tasks, task)
	}

	return tasks, rows.Err()
}

// UpdateTaskStatus updates the status of a task
func (r *taskRepository) UpdateTaskStatus(ctx context.Context, taskID uuid.UUID, status string) error {
	query := `
		UPDATE tasks
		SET status = $1::task_status,
		    updated_at = NOW(),
		    completed_at = CASE WHEN $1 = 'completed' THEN NOW() ELSE completed_at END
		WHERE id = $2
	`

	_, err := resultDB(ctx, r.db).Exec(ctx, query, status, taskID)
	return err
}

// CancelOverduePendingTasks cancels pending tasks stranded past their slot;
// see the interface comment for why.
func (r *taskRepository) CancelOverduePendingTasks(ctx context.Context, taskType string, overdue time.Duration) (int64, error) {
	query := `
		UPDATE tasks
		SET status = 'cancelled', updated_at = NOW()
		WHERE task_type = $1
		  AND status = 'pending'
		  AND scheduled_at < NOW() - $2::interval
	`
	tag, err := r.db.Exec(ctx, query, taskType, overdue.String())
	if err != nil {
		return 0, err
	}
	return tag.RowsAffected(), nil
}

// ClaimDueTaskIDs claims up to limit pending tasks whose slot has arrived, oldest
// first, for lease. Another replica skips a claimed task until RecordDispatchAttempt
// releases it or the lease lapses, so each due task is fired by one dispatcher.
func (r *taskRepository) ClaimDueTaskIDs(ctx context.Context, limit int, lease time.Duration) ([]uuid.UUID, time.Time, error) {
	query := `
		UPDATE tasks t
		SET dispatch_claimed_until = NOW() + make_interval(secs => $2)
		FROM (
			SELECT id
			FROM tasks
			WHERE status = 'pending'
			  AND GREATEST(scheduled_at, COALESCE(dispatch_retry_at, scheduled_at)) <= NOW()
			  AND (dispatch_claimed_until IS NULL OR dispatch_claimed_until <= NOW())
			ORDER BY GREATEST(scheduled_at, COALESCE(dispatch_retry_at, scheduled_at)), id
			LIMIT $1
			FOR UPDATE SKIP LOCKED
		) due
		WHERE t.id = due.id
		RETURNING t.id, t.dispatch_claimed_until
	`
	rows, err := r.db.Query(ctx, query, limit, lease.Seconds())
	if err != nil {
		return nil, time.Time{}, err
	}
	defer rows.Close()

	var ids []uuid.UUID
	var claim time.Time
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id, &claim); err != nil {
			return nil, time.Time{}, err
		}
		ids = append(ids, id)
	}
	return ids, claim, rows.Err()
}

// Retry metadata never changes the send's reservation, outcome, or intended schedule.
func (r *taskRepository) RecordDispatchAttempt(ctx context.Context, taskID uuid.UUID, claim time.Time, failed bool, retryAt time.Time) error {
	// A lease that lapsed and was taken again belongs to the other replica now; only our own claim is cleared.
	const release = `dispatch_claimed_until=CASE WHEN dispatch_claimed_until=$3 THEN NULL ELSE dispatch_claimed_until END`
	if failed {
		_, err := r.db.Exec(ctx, `UPDATE tasks SET dispatch_retry_at=$2,
		    dispatch_failure_since=COALESCE(dispatch_failure_since,NOW()),dispatch_failure_at=NOW(),
		    `+release+`
		    WHERE id=$1 AND status='pending'`, taskID, retryAt, claim)
		return err
	}
	_, err := r.db.Exec(ctx, `UPDATE tasks SET dispatch_retry_at=CASE
	    WHEN status='pending' AND scheduled_at<=NOW() THEN GREATEST(dispatch_retry_at,$2)
	    ELSE NULL END,
	    dispatch_failure_since=NULL,dispatch_failure_at=NULL,`+release+` WHERE id=$1`, taskID, retryAt, claim)
	return err
}

// ReleaseDispatchClaims hands claimed tasks that never ran back to the next poll, unless another replica has claimed them since.
func (r *taskRepository) ReleaseDispatchClaims(ctx context.Context, taskIDs []uuid.UUID, claim time.Time) error {
	if len(taskIDs) == 0 {
		return nil
	}
	_, err := r.db.Exec(ctx, `UPDATE tasks SET dispatch_claimed_until=NULL WHERE id = ANY($1) AND dispatch_claimed_until = $2`, taskIDs, claim)
	return err
}

// UpdateTaskScheduledAt updates the scheduled time and cloud task name
func (r *taskRepository) UpdateTaskScheduledAt(ctx context.Context, taskID uuid.UUID, scheduledAt time.Time, cloudTaskName string) error {
	query := `
		UPDATE tasks
		SET scheduled_at = $1,
		    cloud_task_name = $2,
		    updated_at = NOW()
		WHERE id = $3
	`

	_, err := r.db.Exec(ctx, query, scheduledAt, cloudTaskName, taskID)
	return err
}

// RecordTaskFailure records a task failure
func (r *taskRepository) RecordTaskFailure(ctx context.Context, taskID uuid.UUID, title, message string) error {
	// First update task status to failed
	err := r.UpdateTaskStatus(ctx, taskID, "failed")
	if err != nil {
		return err
	}

	// Then insert failure record
	query := `
		INSERT INTO task_failures (task_id, title, message)
		VALUES ($1, $2, CASE WHEN EXISTS (
		  SELECT 1 FROM placement_results pr JOIN placement_tests pt ON pt.id=pr.test_id
		  WHERE pr.task_id=$1 AND pt.panel='managed') THEN 'Managed placement send failed' ELSE $3 END)
		ON CONFLICT (task_id) DO UPDATE
		SET title = EXCLUDED.title,
		    message = EXCLUDED.message
	`

	_, err = resultDB(ctx, r.db).Exec(ctx, query, taskID, title, message)
	return err
}

// DeleteTask deletes a task and all related data
func (r *taskRepository) DeleteTask(ctx context.Context, taskID uuid.UUID) error {
	query := `DELETE FROM tasks WHERE id = $1`
	_, err := r.db.Exec(ctx, query, taskID)
	return err
}

// CreateTaskWithLock creates a campaign task with a PostgreSQL advisory lock.
// It returns false when the campaign already has a pending wakeup task.
func (r *taskRepository) CreateTaskWithLock(ctx context.Context, task *Task, campaignTask *CampaignTask) (bool, error) {
	return r.createCampaignTaskWithLock(ctx, task, campaignTask, uuid.Nil)
}

func (r *taskRepository) CreateCampaignReplayTask(ctx context.Context, task *Task, campaignTask *CampaignTask, sourceTaskID uuid.UUID) (bool, error) {
	if sourceTaskID == uuid.Nil || task == nil || task.TaskType != "campaign" || campaignTask == nil || campaignTask.CampaignID == nil || campaignTask.ContactID != nil || campaignTask.SequenceID != nil {
		return false, ErrCampaignReplayUnverified
	}
	return r.createCampaignTaskWithLock(ctx, task, campaignTask, sourceTaskID)
}

func (r *taskRepository) createCampaignTaskWithLock(ctx context.Context, task *Task, campaignTask *CampaignTask, sourceTaskID uuid.UUID) (bool, error) {
	if task == nil || (campaignTask != nil && campaignTask.TaskID != task.ID) {
		return false, ErrCampaignReplayUnverified
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer tx.Rollback(ctx)

	// Acquire advisory lock based on campaign ID
	if campaignTask != nil && campaignTask.CampaignID != nil {
		_, err = tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext('campaign_task_' || $1::text))`, *campaignTask.CampaignID)
		if err != nil {
			return false, err
		}
		if sourceTaskID != uuid.Nil {
			var verified bool
			err = tx.QueryRow(ctx, `SELECT true FROM task_dead_letters d JOIN tasks t ON t.id=d.task_id
			 JOIN campaign_tasks ct ON ct.task_id=t.id WHERE t.id=$1 AND ct.campaign_id=$2
			 AND t.email_account_id=$3 AND d.status='pending' AND `+campaignReplayTaskPredicate+` AND `+campaignWakeupReplayPredicate+`
			 FOR UPDATE OF d,t,ct`, sourceTaskID, *campaignTask.CampaignID, task.EmailAccountID).Scan(&verified)
			if errors.Is(err, pgx.ErrNoRows) {
				return false, ErrCampaignReplayUnverified
			}
			if err != nil {
				return false, err
			}
		}

		var existing uuid.UUID
		err = tx.QueryRow(ctx, `
			SELECT t.id
			FROM tasks t
			INNER JOIN campaign_tasks ct ON ct.task_id = t.id
			WHERE ct.campaign_id = $1
			  AND t.status = 'pending'
			LIMIT 1
		`, *campaignTask.CampaignID).Scan(&existing)
		if err == nil {
			return false, nil
		}
		if err != pgx.ErrNoRows {
			return false, err
		}
	}

	// Create task
	taskQuery := `
		INSERT INTO tasks (id, task_type, email_account_id, status, message_id, scheduled_at, created_at, updated_at)
		VALUES ($1, $2, $3, $4, $5, $6, NOW(), NOW())
	`
	_, err = tx.Exec(ctx, taskQuery, task.ID, task.TaskType, task.EmailAccountID, task.Status, task.MessageID, task.ScheduledAt)
	if err != nil {
		return false, err
	}

	// Create campaign task entry if provided
	if campaignTask != nil {
		intent := CampaignDispatchUnverified
		if task.TaskType == "campaign" && campaignTask.CampaignID != nil && campaignTask.ContactID == nil && campaignTask.SequenceID == nil {
			intent = CampaignDispatchWakeup
		}
		ctQuery := `INSERT INTO campaign_tasks (task_id, campaign_id, contact_id, sequence_id, dispatch_intent) VALUES ($1, $2, $3, $4, $5)`
		_, err = tx.Exec(ctx, ctQuery, campaignTask.TaskID, campaignTask.CampaignID, campaignTask.ContactID, campaignTask.SequenceID, intent)
		if err != nil {
			return false, err
		}
	}

	return true, tx.Commit(ctx)
}

// CreateWarmupTaskWithLock creates one pending warmup wakeup per mailbox.
// It returns false when the account already has a pending warmup task.
func (r *taskRepository) DirectPendingWarmupTask(ctx context.Context, accountID, targetAccountID uuid.UUID, at time.Time) (bool, error) {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer tx.Rollback(ctx)

	// Same lock CreateWarmupTaskWithLock takes, so a reply-back and a normal
	// reschedule cannot interleave on one mailbox.
	if _, err := tx.Exec(ctx,
		`SELECT pg_advisory_xact_lock(hashtext('warmup_task_' || $1::text))`, accountID); err != nil {
		return false, err
	}

	var taskID uuid.UUID
	err = tx.QueryRow(ctx, `
		UPDATE tasks
		   SET scheduled_at = $2, updated_at = NOW()
		 WHERE email_account_id = $1
		   AND task_type = 'warmup'
		   AND status = 'pending'
		   AND (scheduled_at IS NULL OR scheduled_at > $2)
		   AND id = (
		       SELECT id FROM tasks
		        WHERE email_account_id = $1 AND task_type = 'warmup' AND status = 'pending'
		        ORDER BY scheduled_at NULLS FIRST
		        LIMIT 1
		   )
		RETURNING id
	`, accountID, at).Scan(&taskID)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}

	if _, err := tx.Exec(ctx,
		`UPDATE warmup_tasks SET target_account_id = $2 WHERE task_id = $1`, taskID, targetAccountID); err != nil {
		return false, err
	}
	if err := tx.Commit(ctx); err != nil {
		return false, err
	}
	return true, nil
}

func (r *taskRepository) CreateWarmupTaskWithLock(ctx context.Context, task *Task, warmupTask *WarmupTask) (bool, error) {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer tx.Rollback(ctx)

	_, err = tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext('warmup_task_' || $1::text))`, task.EmailAccountID)
	if err != nil {
		return false, err
	}

	var existing uuid.UUID
	err = tx.QueryRow(ctx, `
		SELECT id
		FROM tasks
		WHERE email_account_id = $1
		  AND task_type = 'warmup'
		  AND status = 'pending'
		LIMIT 1
	`, task.EmailAccountID).Scan(&existing)
	if err == nil {
		return false, nil
	}
	if err != pgx.ErrNoRows {
		return false, err
	}

	taskQuery := `
		INSERT INTO tasks (id, task_type, email_account_id, status, message_id, scheduled_at, created_at, updated_at)
		VALUES ($1, $2, $3, $4, $5, $6, NOW(), NOW())
	`
	_, err = tx.Exec(ctx, taskQuery, task.ID, task.TaskType, task.EmailAccountID, task.Status, task.MessageID, task.ScheduledAt)
	if err != nil {
		return false, err
	}

	_, err = tx.Exec(ctx, `
		INSERT INTO warmup_tasks (task_id, target_account_id)
		VALUES ($1, $2)
	`, warmupTask.TaskID, warmupTask.TargetAccountID)
	if err != nil {
		return false, err
	}

	return true, tx.Commit(ctx)
}

// UpdateTaskStatusWithLock updates task status with an advisory lock to prevent race conditions
func (r *taskRepository) UpdateTaskStatusWithLock(ctx context.Context, taskID uuid.UUID, status string) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	// Acquire advisory lock on task ID
	_, err = tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtext($1::text))`, taskID)
	if err != nil {
		return err
	}

	// Update status
	query := `
		UPDATE tasks
		SET status = $1::task_status,
		    updated_at = NOW(),
		    completed_at = CASE WHEN $1 = 'completed' THEN NOW() ELSE completed_at END
		WHERE id = $2
	`
	_, err = tx.Exec(ctx, query, status, taskID)
	if err != nil {
		return err
	}

	return tx.Commit(ctx)
}

// CompleteSendTask is the completion write after a send is handed off. A
// release from the start gate may land first and cancel the task; it stands.
// completed_at keeps the reservation's time, the clock the start check spaces sends by.
func (r *taskRepository) CompleteSendTask(ctx context.Context, taskID uuid.UUID) (bool, error) {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return false, err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	// The row lock waits out a release in flight and reads what it committed.
	var released bool
	if err = tx.QueryRow(ctx, `SELECT send_released_at IS NOT NULL FROM tasks WHERE id = $1 FOR UPDATE`, taskID).Scan(&released); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	if released {
		return true, nil
	}
	if _, err = tx.Exec(ctx, `
		UPDATE tasks
		SET status = 'completed', updated_at = NOW(), completed_at = COALESCE(completed_at, NOW())
		WHERE id = $1 AND status IN ('active', 'completed')
	`, taskID); err != nil {
		return false, err
	}
	return false, tx.Commit(ctx)
}

// UpdateTaskMessageID persists the outbound Message-ID on the task row. Warmup
// reply threading depends on this: GetLatestReplyCandidate filters on
// message_id <> ”, so without persisting it here the reply path never finds a
// prior message to reply to and warmup conversations never thread.
func (r *taskRepository) UpdateTaskMessageID(ctx context.Context, taskID uuid.UUID, messageID string) error {
	_, err := resultDB(ctx, r.db).Exec(ctx,
		`UPDATE tasks SET message_id = $1, updated_at = NOW() WHERE id = $2`,
		messageID, taskID)
	return err
}

// UpdateTaskThreadID persists the provider-side conversation handle the worker
// reported for a send. Only Gmail has one, and it is the only thing that makes
// a follow-up land in the same thread in the SENDER's mailbox: a matching
// Subject and In-Reply-To are not enough (issue #472). Guarded on a change so
// the common "already recorded" case writes nothing.
func (r *taskRepository) UpdateTaskThreadID(ctx context.Context, taskID uuid.UUID, threadID string) error {
	_, err := resultDB(ctx, r.db).Exec(ctx,
		`UPDATE tasks SET thread_id = $1, updated_at = NOW() WHERE id = $2 AND thread_id <> $1`,
		threadID, taskID)
	return err
}

// UpdateTaskEmailAccount records the mailbox a task is sending from. A campaign
// chain creates its successor before rotation has chosen a mailbox for it, so
// the row is seeded with the previous tick's pick and corrected here. Everything
// that attributes a send to a mailbox reads tasks.email_account_id — the daily
// budget, the min-gap clock, rotation's last-send fallback, bounce and complaint
// rates, the contact's activity feed — so a stale value charges one mailbox for
// another's mail (issue #392).
func (r *taskRepository) UpdateTaskEmailAccount(ctx context.Context, taskID, accountID uuid.UUID) error {
	_, err := r.db.Exec(ctx,
		`UPDATE tasks SET email_account_id = $1, updated_at = NOW() WHERE id = $2`,
		accountID, taskID)
	return err
}

// UpdateTaskReplyTo records the Reply-To a send carries. It is the evidence
// that lets a reply landing in that address's mailbox count for the campaign.
func (r *taskRepository) UpdateTaskReplyTo(ctx context.Context, taskID uuid.UUID, replyTo string) error {
	_, err := r.db.Exec(ctx,
		`UPDATE tasks SET reply_to = $1, updated_at = NOW() WHERE id = $2 AND reply_to <> $1`,
		replyTo, taskID)
	return err
}

// UpdateCampaignTaskTracking updates the campaign task with contact_id and sequence_id
// This is called when the task is processed and we know which contact/sequence to send to
// These IDs are needed for tracking pixel/click events to record progress.
// A retry may send a different pair, so the recorded subject is cleared with it.
func (r *taskRepository) UpdateCampaignTaskTracking(ctx context.Context, taskID, contactID, sequenceID uuid.UUID) error {
	query := `
		UPDATE campaign_tasks
		SET contact_id = $2, sequence_id = $3, subject = NULL
		WHERE task_id = $1
	`

	tag, err := r.db.Exec(ctx, query, taskID, contactID, sequenceID)
	if err == nil && tag.RowsAffected() != 1 {
		return pgx.ErrNoRows
	}
	return err
}

// UpdateCampaignTaskSubject records the rendered subject a campaign send carries.
func (r *taskRepository) UpdateCampaignTaskSubject(ctx context.Context, taskID uuid.UUID, subject string) error {
	_, err := r.db.Exec(ctx, `UPDATE campaign_tasks SET subject = CASE WHEN btrim($2) = '' THEN NULL ELSE $2 END WHERE task_id = $1`, taskID, subject)
	return err
}

// ListScheduledInOrg returns the organization's user-initiated email tasks
// still in 'pending' state, ordered by scheduled_at. Joins tasks → email_tasks
// → email_accounts so callers don't need three lookups per row.
func (r *taskRepository) ListScheduledInOrg(ctx context.Context, orgID uuid.UUID, accountIDs []uuid.UUID, limit int) ([]ScheduledEmailItem, error) {
	if limit <= 0 || limit > 500 {
		limit = 200
	}
	query := `
		SELECT
			t.id,
			t.scheduled_at,
			t.created_at,
			ea.id,
			ea.email,
			COALESCE(ea.name, ''),
			et.to_addrs,
			et.cc,
			et.bcc,
			et.subject,
			-- A forward with no note previews the message it forwards.
			CASE WHEN btrim(et.body_plain) = '' THEN et.forwarded_plain ELSE et.body_plain END,
			et.body_html,
			COALESCE(et.thread_id, et.forward_thread_id)
		FROM tasks t
		INNER JOIN email_tasks et ON et.task_id = t.id
		INNER JOIN email_accounts ea ON ea.id = t.email_account_id
		WHERE ea.organization_id = $1
		  AND t.task_type = 'email'
		  AND t.status = 'pending'
		  AND (COALESCE(cardinality($3::uuid[]), 0) = 0 OR ea.id = ANY($3::uuid[]))
		ORDER BY t.scheduled_at ASC NULLS LAST, t.created_at ASC
		LIMIT $2
	`
	rows, err := r.db.Query(ctx, query, orgID, limit, accountIDs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	items := make([]ScheduledEmailItem, 0)
	for rows.Next() {
		var it ScheduledEmailItem
		var scheduledAt sql.NullTime
		if err := rows.Scan(
			&it.TaskID,
			&scheduledAt,
			&it.CreatedAt,
			&it.AccountID,
			&it.AccountEmail,
			&it.AccountName,
			&it.To,
			&it.CC,
			&it.BCC,
			&it.Subject,
			&it.Body,
			&it.BodyHTML,
			&it.ThreadID,
		); err != nil {
			return nil, err
		}
		if scheduledAt.Valid {
			it.ScheduledAt = scheduledAt.Time
		}
		items = append(items, it)
	}
	return items, rows.Err()
}

// ListScheduledInOrgByThread is ListScheduledInOrg scoped to a
// single thread. Same join + tenant enforcement, plus an extra
// thread_id filter. Empty threadID is treated as "no rows" so the
// caller can't accidentally fall back to the full list.
func (r *taskRepository) ListScheduledInOrgByThread(ctx context.Context, orgID uuid.UUID, threadID string, accountIDs []uuid.UUID, limit int) ([]ScheduledEmailItem, error) {
	if threadID == "" {
		return []ScheduledEmailItem{}, nil
	}
	if limit <= 0 || limit > 200 {
		limit = 100
	}
	query := `
		SELECT
			t.id,
			t.scheduled_at,
			t.created_at,
			ea.id,
			ea.email,
			COALESCE(ea.name, ''),
			et.to_addrs,
			et.cc,
			et.bcc,
			et.subject,
			-- A forward with no note previews the message it forwards.
			CASE WHEN btrim(et.body_plain) = '' THEN et.forwarded_plain ELSE et.body_plain END,
			et.body_html,
			COALESCE(et.thread_id, et.forward_thread_id)
		FROM tasks t
		INNER JOIN email_tasks et ON et.task_id = t.id
		INNER JOIN email_accounts ea ON ea.id = t.email_account_id
		WHERE ea.organization_id = $1
		  AND t.task_type = 'email'
		  AND t.status = 'pending'
		  AND (et.thread_id = $2 OR et.forward_thread_id = $2)
		  AND (COALESCE(cardinality($4::uuid[]), 0) = 0 OR ea.id = ANY($4::uuid[]))
		ORDER BY t.scheduled_at ASC NULLS LAST, t.created_at ASC
		LIMIT $3
	`
	rows, err := r.db.Query(ctx, query, orgID, threadID, limit, accountIDs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	items := make([]ScheduledEmailItem, 0)
	for rows.Next() {
		var it ScheduledEmailItem
		var scheduledAt sql.NullTime
		if err := rows.Scan(
			&it.TaskID,
			&scheduledAt,
			&it.CreatedAt,
			&it.AccountID,
			&it.AccountEmail,
			&it.AccountName,
			&it.To,
			&it.CC,
			&it.BCC,
			&it.Subject,
			&it.Body,
			&it.BodyHTML,
			&it.ThreadID,
		); err != nil {
			return nil, err
		}
		if scheduledAt.Valid {
			it.ScheduledAt = scheduledAt.Time
		}
		items = append(items, it)
	}
	return items, rows.Err()
}

// CountScheduledInOrg returns how many email tasks are pending across
// every mailbox in the organization. Cheap enough to fold into the overview
// payload.
func (r *taskRepository) CountScheduledInOrg(ctx context.Context, orgID uuid.UUID) (int64, error) {
	query := `
		SELECT COUNT(*)
		FROM tasks t
		INNER JOIN email_accounts ea ON ea.id = t.email_account_id
		WHERE ea.organization_id = $1
		  AND t.task_type = 'email'
		  AND t.status = 'pending'
	`
	var n int64
	err := r.db.QueryRow(ctx, query, orgID).Scan(&n)
	return n, err
}

// ScheduledCancelOutcome is how a cancel of a scheduled email ended.
type ScheduledCancelOutcome int

const (
	// ScheduledCancelNotFound: no such email task in the organization's reach.
	ScheduledCancelNotFound ScheduledCancelOutcome = iota
	// ScheduledCancelled: the task was pending and is now cancelled.
	ScheduledCancelled
	// ScheduledCancelNotPending: the task exists but already left pending.
	ScheduledCancelNotPending
)

// CancelScheduledInOrg is a compare-and-set from pending, tenant-scoped through the mailbox.
func (r *taskRepository) CancelScheduledInOrg(ctx context.Context, taskID, orgID uuid.UUID, accountIDs []uuid.UUID) (*string, ScheduledCancelOutcome, error) {
	query := `
		WITH target AS (
			SELECT t.id
			FROM tasks t
			JOIN email_accounts ea ON ea.id = t.email_account_id
			WHERE t.id = $1
			  AND ea.organization_id = $2
			  AND t.task_type = 'email'
			  AND (COALESCE(cardinality($3::uuid[]), 0) = 0 OR ea.id = ANY($3::uuid[]))
		), cancelled AS (
			UPDATE tasks t
			SET status = 'cancelled',
			    updated_at = NOW()
			FROM target
			WHERE t.id = target.id
			  AND t.status = 'pending'
			RETURNING t.cloud_task_name
		)
		SELECT EXISTS (SELECT 1 FROM target), EXISTS (SELECT 1 FROM cancelled), (SELECT cloud_task_name FROM cancelled)
	`
	var found, cancelled bool
	var cloudTaskName *string
	if err := r.db.QueryRow(ctx, query, taskID, orgID, accountIDs).Scan(&found, &cancelled, &cloudTaskName); err != nil {
		return nil, ScheduledCancelNotFound, err
	}
	switch {
	case cancelled:
		return cloudTaskName, ScheduledCancelled, nil
	case found:
		return nil, ScheduledCancelNotPending, nil
	default:
		return nil, ScheduledCancelNotFound, nil
	}
}

// ClaimPendingTask is the only pending-to-active transition an executor takes.
func (r *taskRepository) ClaimPendingTask(ctx context.Context, taskID uuid.UUID) (bool, error) {
	tag, err := r.db.Exec(ctx, `UPDATE tasks SET status = 'active', updated_at = NOW() WHERE id = $1 AND status = 'pending'`, taskID)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() == 1, nil
}

// ProviderThreadForMailbox returns the provider thread the mailbox holds for a
// unibox conversation: the conversation's own id when the mailbox has a message
// in it (synced, or sent and not yet synced back), else the thread its latest
// earlier reply into the conversation landed in, else "". A forward filed into
// the conversation is not in its provider thread, so it does not count.
func (r *taskRepository) ProviderThreadForMailbox(ctx context.Context, emailAccountID uuid.UUID, threadID string) (string, error) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return "", nil
	}
	var handle string
	err := r.db.QueryRow(ctx, `
		SELECT CASE
			WHEN EXISTS (SELECT 1 FROM unibox_emails WHERE email_id = $1 AND thread_id = $2 AND NOT filed_forward)
			  OR EXISTS (SELECT 1 FROM tasks WHERE email_account_id = $1 AND status = 'completed' AND thread_id = $2)
			THEN $2
			ELSE COALESCE((
				SELECT t.thread_id
				FROM tasks t
				JOIN email_tasks et ON et.task_id = t.id
				WHERE t.email_account_id = $1
				  AND t.task_type = 'email'
				  AND t.status = 'completed'
				  AND t.thread_id <> ''
				  AND et.thread_id = $2
				ORDER BY t.completed_at DESC NULLS LAST
				LIMIT 1
			), '')
		END`, emailAccountID, threadID).Scan(&handle)
	return handle, err
}

// MarkDirectOpened records the first open and lets a later human open replace a machine open.
func (r *taskRepository) MarkDirectOpened(ctx context.Context, taskID uuid.UUID, at time.Time, machine bool) (bool, error) {
	const query = `
		UPDATE email_tasks
		SET opened_at = $2,
		    opened_machine = $3
		WHERE task_id = $1
		  AND tracked
		  AND (opened_at IS NULL OR (opened_machine AND NOT $3))
	`
	tag, err := r.db.Exec(ctx, query, taskID, at, machine)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// MarkDirectClicked counts a click and keeps the latest event time.
func (r *taskRepository) MarkDirectClicked(ctx context.Context, taskID uuid.UUID, at time.Time) (bool, error) {
	const query = `
		UPDATE email_tasks
		SET clicked_at = GREATEST(COALESCE(clicked_at, $2), $2),
		    click_count = click_count + 1
		WHERE task_id = $1 AND tracked
		RETURNING click_count
	`
	var count int
	if err := r.db.QueryRow(ctx, query, taskID, at).Scan(&count); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return false, nil
		}
		return false, err
	}
	return count == 1, nil
}

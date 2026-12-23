package repository

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/mail"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/warmbly/warmbly/internal/models"
)

var ErrSendAdmissionDenied = errors.New("current send authority or capacity unavailable")

var ErrCampaignDailyLimit = fmt.Errorf("%w: campaign daily limit reached for this mailbox", ErrSendAdmissionDenied)

// ErrProviderSkipped refuses a campaign send whose recipient's provider the campaign's rules now skip.
var ErrProviderSkipped = fmt.Errorf("%w: the campaign skips the recipient's email provider", ErrSendAdmissionDenied)

var ErrMailboxSendingPlan = fmt.Errorf("%w: mailbox's current sending plan has no capacity", ErrSendAdmissionDenied)

// ErrSendNotDue refuses a send whose start falls outside its mailbox's calendar or pacing.
var ErrSendNotDue = fmt.Errorf("%w: send is outside its mailbox's sending hours or spacing", ErrSendAdmissionDenied)

// ErrSendNotStarted is a send released before its executor started, for a reason other than an admission rule.
var ErrSendNotStarted = errors.New("send was released before it started")

var ErrManualSendLimit = fmt.Errorf("%w: manual send fair-use limit reached for this mailbox", ErrSendAdmissionDenied)

// ManualSendLimitError names the fair-use bound a manual send ran into.
type ManualSendLimitError struct {
	Window models.ManualSendWindow
	Limit  int
}

func (e *ManualSendLimitError) Error() string {
	return fmt.Sprintf("%v (%s: %d recipients)", ErrManualSendLimit, e.Window, e.Limit)
}

func (e *ManualSendLimitError) Unwrap() error { return ErrManualSendLimit }

var ErrRecipientSuppressed = fmt.Errorf("%w: a recipient is on the workspace suppression list", ErrSendAdmissionDenied)

// RecipientSuppressedError names the recipient the suppression list matched.
type RecipientSuppressedError struct {
	Address string
}

func (e *RecipientSuppressedError) Error() string {
	return fmt.Sprintf("%v (%s)", ErrRecipientSuppressed, e.Address)
}

func (e *RecipientSuppressedError) Unwrap() error { return ErrRecipientSuppressed }

func SendAdmissionCode(err error) string {
	switch {
	case errors.Is(err, ErrCampaignDailyLimit):
		return "CAMPAIGN_DAILY_LIMIT_REACHED"
	case errors.Is(err, ErrProviderSkipped):
		return "PROVIDER_SKIPPED"
	case errors.Is(err, ErrMailboxSendingPlan):
		return "MAILBOX_SENDING_PLAN_DENIED"
	case errors.Is(err, ErrManualSendLimit):
		return "MANUAL_SEND_LIMIT_REACHED"
	case errors.Is(err, ErrRecipientSuppressed):
		return "RECIPIENT_SUPPRESSED"
	case errors.Is(err, ErrSendNotDue):
		return "SEND_NOT_DUE"
	case errors.Is(err, ErrSendNotStarted):
		return "SEND_NOT_STARTED"
	case errors.Is(err, ErrSendAdmissionDenied):
		return "SEND_ADMISSION_DENIED"
	default:
		return ""
	}
}

type OutboundReservation struct {
	TaskID         uuid.UUID
	MailboxID      uuid.UUID
	OrganizationID uuid.UUID
	WorkerID       uuid.UUID
	Provider       models.InboxProvider
	Recipients     []string
	// ManualPlanAllowance bounds the workspace's manual (unibox) recipients
	// in 24 hours across its mailboxes; 0 means no plan bound.
	ManualPlanAllowance int
}

type OutboundAdmissionRepository interface {
	ReserveOutbound(context.Context, OutboundReservation) (uuid.UUID, error)
	InspectOutbound(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, bool) (*WarmupDispatchState, error)
	BeginOutbound(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, uuid.UUID) (*WarmupDispatchState, error)
	FinishOutbound(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, models.SendEmailResult) error
	// CancelOutbound releases a send that never started; reason is what the campaign log records.
	CancelOutbound(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, uuid.UUID, error) error
}

func recipientOccurrences(in []string) ([]string, error) {
	if len(in) == 0 || len(in) > 1000 {
		return nil, ErrSendAdmissionDenied
	}
	out := make([]string, 0, len(in))
	for _, raw := range in {
		if strings.ContainsAny(raw, "\r\n\x00") {
			return nil, ErrSendAdmissionDenied
		}
		a, err := mail.ParseAddress(raw)
		if err != nil {
			return nil, ErrSendAdmissionDenied
		}
		out = append(out, strings.ToLower(strings.TrimSpace(a.Address)))
	}
	return out, nil
}

func MatchOutboundRecipients(expected, actual []string) bool {
	want, err := recipientOccurrences(expected)
	if err != nil {
		return false
	}
	got, err := recipientOccurrences(actual)
	if err != nil {
		return false
	}
	sort.Strings(want)
	sort.Strings(got)
	return strings.Join(want, "\x00") == strings.Join(got, "\x00")
}

func sendAuthority(ctx context.Context, tx pgx.Tx, task, mailbox, org, worker uuid.UUID, provider string, ownReservation bool) (string, error) {
	var lane string
	var allowed bool
	err := tx.QueryRow(ctx, `SELECT t.task_type, ea.status='active' AND ea.organization_id=$3 AND ea.provider::text=$5
	 AND o.risk_state<>'suspended' AND `+partnerLaneSQL("ea", "t.task_type::text")+`
	 AND (NOT ea.send_recovery_hold OR ($6 AND ea.send_recovery_reason='unknown' AND ea.send_recovery_task_id=t.id))
	 AND (ea.send_cooldown_until IS NULL OR ea.send_cooldown_until<=NOW())
	 AND ea.worker_id=$4 AND NOT `+instanceExecutedSQL("ea.id")+`
	 AND EXISTS(SELECT 1 FROM fleet_nodes n WHERE n.id=$4 AND n.warmup_send_protocol>=2 AND n.active AND n.last_seen_at>NOW()-INTERVAL '10 minutes')
	 AND (t.task_type NOT IN ('warmup','placement') OR ea.test_mode IS NULL OR ea.test_mode='legacy' OR ea.test_mode='diagnostic' AND ea.test_send_enabled)
	 AND t.send_result_applied_at IS NULL AND ((NOT $6 AND t.status='active') OR ($6 AND t.status='completed'))
	 AND t.campaign_send_isolated_at IS NULL
	 FROM tasks t JOIN email_accounts ea ON ea.id=t.email_account_id JOIN organizations o ON o.id=ea.organization_id
	 WHERE t.id=$1 AND ea.id=$2`, task, mailbox, org, worker, provider, ownReservation).Scan(&lane, &allowed)
	if err != nil {
		return "", err
	}
	// A lane outside these, such as a leftover cloud_warmup task, is never sent.
	if !allowed || lane != "warmup" && lane != "campaign" && lane != "email" && lane != "placement" {
		return "", ErrSendAdmissionDenied
	}
	return lane, nil
}

func lockSend(ctx context.Context, tx pgx.Tx, task, mailbox uuid.UUID) error {
	if err := lockWarmupParticipation(ctx, tx, task, mailbox); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1,268))`, task.String()); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1,269))`, mailbox.String())
	return err
}

type outboundUsage struct{ today, rolling, campaign, diagnostic int }

// The managed preview and the final admission count the same attempts and outstanding reservations.
func countOutboundUsage(ctx context.Context, db sendResultDB, mailbox, task uuid.UUID, timezone string) (outboundUsage, error) {
	// Calendar counters and rolling recipient occurrences are independent constraints.
	var attemptedRecipients, attemptedToday int
	err := db.QueryRow(ctx, `SELECT COALESCE(SUM(recipient_count) FILTER(WHERE attempted_at>NOW()-INTERVAL '24 hours'),0),
	 COUNT(*) FILTER(WHERE (attempted_at AT TIME ZONE $2)::date=(NOW() AT TIME ZONE $2)::date)
	 FROM outbound_attempts a WHERE email_account_id=$1
	 AND NOT EXISTS(SELECT 1 FROM tasks m WHERE m.id=a.task_id AND m.task_type='email')`, mailbox, timezone).Scan(&attemptedRecipients, &attemptedToday)
	if err != nil {
		return outboundUsage{}, err
	}
	var reservedAttemptRecipients, reservedAttemptsToday int
	err = db.QueryRow(ctx, `SELECT COALESCE(SUM(GREATEST(1,cardinality(send_recipients))) FILTER(WHERE COALESCE(send_reserved_at,completed_at)>NOW()-INTERVAL '24 hours'),0),
	 COUNT(*) FILTER(WHERE COALESCE(send_business_day,(completed_at AT TIME ZONE $3)::date)=(NOW() AT TIME ZONE $3)::date)
	 FROM tasks t WHERE email_account_id=$1 AND id<>$2 AND task_type IN('campaign','warmup','placement','cloud_warmup')
	 AND ((send_reserved_at IS NOT NULL AND send_released_at IS NULL) OR (send_reserved_at IS NULL AND status='completed' AND completed_at IS NOT NULL
	 AND (task_type<>'campaign' OR EXISTS(SELECT 1 FROM campaign_tasks ct WHERE ct.task_id=t.id AND ct.sequence_id IS NOT NULL))))
	 AND NOT EXISTS(SELECT 1 FROM outbound_attempts a WHERE a.nonce=t.send_executor_nonce)`, mailbox, task, timezone).Scan(&reservedAttemptRecipients, &reservedAttemptsToday)
	if err != nil {
		return outboundUsage{}, err
	}
	occurrences := attemptedRecipients + reservedAttemptRecipients
	var dayTotal, dayCold, dayDiagnostic int
	err = db.QueryRow(ctx, `SELECT COUNT(*),COUNT(*) FILTER(WHERE task_type='campaign'),COUNT(*) FILTER(WHERE task_type IN ('warmup','placement','cloud_warmup')) FROM tasks t
	 WHERE email_account_id=$1 AND id<>$2 AND task_type IN ('campaign','warmup','placement','cloud_warmup')
	 AND COALESCE(send_business_day,(completed_at AT TIME ZONE $3)::date)=(NOW() AT TIME ZONE $3)::date
	 AND ((send_reserved_at IS NOT NULL AND send_released_at IS NULL) OR (send_reserved_at IS NULL AND status='completed' AND completed_at IS NOT NULL
	 AND (task_type<>'campaign' OR EXISTS(SELECT 1 FROM campaign_tasks ct WHERE ct.task_id=t.id AND ct.sequence_id IS NOT NULL))))`, mailbox, task, timezone).Scan(&dayTotal, &dayCold, &dayDiagnostic)
	if err != nil {
		return outboundUsage{}, err
	}
	return outboundUsage{today: max(dayTotal, attemptedToday+reservedAttemptsToday), rolling: occurrences, campaign: dayCold, diagnostic: dayDiagnostic}, nil
}

func (r *taskRepository) ReserveOutbound(ctx context.Context, in OutboundReservation) (uuid.UUID, error) {
	recipients, err := recipientOccurrences(in.Recipients)
	if err != nil {
		return uuid.Nil, err
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return uuid.Nil, err
	}
	defer tx.Rollback(ctx)
	if err = lockSend(ctx, tx, in.TaskID, in.MailboxID); err != nil {
		return uuid.Nil, err
	}
	var existing *uuid.UUID
	var released *time.Time
	err = tx.QueryRow(ctx, `SELECT send_executor_nonce,send_released_at FROM tasks WHERE id=$1 AND email_account_id=$2`, in.TaskID, in.MailboxID).Scan(&existing, &released)
	if err != nil {
		return uuid.Nil, err
	}
	if existing != nil && released == nil {
		return uuid.Nil, ErrSendAdmissionDenied
	}
	var warmupNonce *uuid.UUID
	err = tx.QueryRow(ctx, `SELECT dispatch_nonce FROM warmup_tasks WHERE task_id=$1`, in.TaskID).Scan(&warmupNonce)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, err
	}
	lane, err := sendAuthority(ctx, tx, in.TaskID, in.MailboxID, in.OrganizationID, in.WorkerID, string(in.Provider), warmupNonce != nil)
	if err != nil {
		return uuid.Nil, err
	}
	if err = checkSendRecipients(ctx, tx, in.TaskID, in.OrganizationID, lane, recipients); err != nil {
		return uuid.Nil, err
	}
	if lane == "placement" {
		if err = checkManagedPlacement(ctx, tx, in.TaskID, in.MailboxID, in.OrganizationID, recipients, false); err != nil {
			return uuid.Nil, err
		}
	}
	var timezone string
	var campaignCap, warmupCap int
	var shared, rolling, advisorCap *int
	err = tx.QueryRow(ctx, `SELECT COALESCE(NULLIF(ea.timezone,''),NULLIF(o.timezone,''),'UTC'),ea.campaign_limit,ea.warmup_max,ea.shared_daily_limit,ea.rolling_recipient_limit,ea.advisor_cold_cap
	 FROM email_accounts ea JOIN organizations o ON o.id=ea.organization_id WHERE ea.id=$1 FOR UPDATE OF ea`, in.MailboxID).Scan(&timezone, &campaignCap, &warmupCap, &shared, &rolling, &advisorCap)
	if err != nil {
		return uuid.Nil, err
	}
	if lane == "email" {
		if err = checkManualSendFairUse(ctx, tx, in.TaskID, in.MailboxID, len(recipients)); err != nil {
			return uuid.Nil, err
		}
		if err = checkManualSendPlan(ctx, tx, in.TaskID, in.OrganizationID, len(recipients), in.ManualPlanAllowance); err != nil {
			return uuid.Nil, err
		}
	}
	used, err := countOutboundUsage(ctx, tx, in.MailboxID, in.TaskID, timezone)
	if err != nil {
		return uuid.Nil, err
	}
	sharedCap, rollingCap := max(1, campaignCap+warmupCap), max(1, campaignCap+warmupCap)
	if shared != nil {
		sharedCap = *shared
	}
	if rolling != nil {
		rollingCap = *rolling
	}
	if advisorCap != nil {
		campaignCap = min(campaignCap, *advisorCap)
	}
	// Manual (unibox) mail is a conversation, not outreach: it spends none of
	// these allocations and was held to its own fair use above.
	if lane != "email" && (used.today >= sharedCap || used.rolling+len(recipients) > rollingCap || lane == "campaign" && used.campaign >= campaignCap || (lane == "warmup" || lane == "placement") && used.diagnostic >= warmupCap) {
		return uuid.Nil, ErrSendAdmissionDenied
	}
	if lane == "campaign" {
		if err = checkCampaignReservation(ctx, tx, in.TaskID); err != nil {
			return uuid.Nil, err
		}
		if err = checkMailboxSendingPlan(ctx, tx, in.TaskID, in.MailboxID); err != nil {
			return uuid.Nil, err
		}
		if err = checkPartnerDailyCap(ctx, tx, in.TaskID, in.MailboxID); err != nil {
			return uuid.Nil, err
		}
	}
	if lane == "warmup" && warmupNonce == nil {
		return uuid.Nil, ErrSendAdmissionDenied
	}
	if lane == "warmup" {
		if err = checkWarmupRecipientReservation(ctx, tx, in.TaskID, in.MailboxID); err != nil {
			return uuid.Nil, err
		}
	}
	nonce := uuid.New()
	if warmupNonce != nil {
		nonce = *warmupNonce
	}
	_, err = tx.Exec(ctx, `UPDATE tasks SET send_reserved_at=NOW(),send_business_day=(NOW() AT TIME ZONE $2)::date,send_recipients=$3,
	 send_released_at=NULL,send_executor_nonce=$4,send_executor_worker=$5,send_executor_started_at=NULL,send_executor_result=NULL,
	 send_result_state='unknown',status='completed',completed_at=CASE WHEN $6 THEN COALESCE(completed_at,NOW()) ELSE NOW() END WHERE id=$1`, in.TaskID, timezone, recipients, nonce, in.WorkerID, lane == "warmup")
	if err != nil {
		return uuid.Nil, err
	}
	_, err = tx.Exec(ctx, `UPDATE email_accounts SET send_recovery_hold=true,send_recovery_reason='unknown',send_recovery_task_id=$2 WHERE id=$1`, in.MailboxID, in.TaskID)
	if err != nil {
		return uuid.Nil, err
	}
	if err = tx.Commit(ctx); err != nil {
		return uuid.Nil, err
	}
	return nonce, nil
}

// checkManualSendFairUse holds a manual send to the mailbox's fair-use
// allowance, decided from its provider, connection age, warmup standing and
// workspace risk. A reply or forward spends the daily and hourly allowance; a
// send that starts a conversation also spends the new-conversation one.
func checkManualSendFairUse(ctx context.Context, tx pgx.Tx, task, mailbox uuid.UUID, n int) error {
	var standing models.ManualSendStanding
	var provider, risk string
	var connectedSeconds float64
	err := tx.QueryRow(ctx, `SELECT ea.provider::text, ea.email, GREATEST(0,EXTRACT(EPOCH FROM NOW()-ea.created_at))::float8, o.risk_state,
	 COALESCE((SELECT h.state FROM (
	   SELECT p.health_state::text AS state FROM warmup_pool_participants p WHERE p.email_account_id=ea.id
	   UNION ALL SELECT l.health_state FROM warmup_reputation_ledger l WHERE l.organization_id=ea.organization_id AND l.email=lower(btrim(ea.email))
	 ) h ORDER BY array_position(ARRAY['blocked','quarantined','throttled','watch','healthy'], h.state) NULLS LAST LIMIT 1),'healthy')
	 FROM email_accounts ea JOIN organizations o ON o.id=ea.organization_id WHERE ea.id=$1`, mailbox).
		Scan(&provider, &standing.Address, &connectedSeconds, &risk, &standing.Health)
	if err != nil {
		return err
	}
	standing.Provider = models.InboxProvider(provider)
	standing.OrgRisk = models.OrgRiskState(risk)
	standing.ConnectedFor = time.Duration(connectedSeconds * float64(time.Second))

	// No email_tasks row (a test send) is treated as starting a conversation.
	var startsConversation bool
	err = tx.QueryRow(ctx, `SELECT NOT EXISTS(SELECT 1 FROM email_tasks et WHERE et.task_id=$1
	 AND (COALESCE(cardinality(et.in_reply_to),0)>0 OR et.thread_id IS NOT NULL OR et.forward_thread_id IS NOT NULL))`, task).Scan(&startsConversation)
	if err != nil {
		return err
	}
	var used models.ManualSendUsage
	err = tx.QueryRow(ctx, `SELECT COALESCE(SUM(s.n),0), COALESCE(SUM(s.n) FILTER(WHERE s.at>NOW()-INTERVAL '1 hour'),0), COALESCE(SUM(s.n) FILTER(WHERE s.fresh),0)
	 FROM (SELECT GREATEST(1,cardinality(t.send_recipients)) AS n, t.send_reserved_at AS at,
	   NOT (COALESCE(cardinality(et.in_reply_to),0)>0 OR et.thread_id IS NOT NULL OR et.forward_thread_id IS NOT NULL) AS fresh
	   FROM tasks t LEFT JOIN email_tasks et ON et.task_id=t.id
	   WHERE t.email_account_id=$1 AND t.id<>$2 AND t.task_type='email'
	   AND t.send_reserved_at>NOW()-INTERVAL '24 hours' AND t.send_released_at IS NULL) s`, mailbox, task).
		Scan(&used.Day, &used.Hour, &used.NewConversations)
	if err != nil {
		return err
	}
	allowance := models.ManualSendAllowanceFor(standing)
	if window, limit, over := allowance.Exceeded(used, n, startsConversation); over {
		return &ManualSendLimitError{Window: window, Limit: limit}
	}
	return nil
}

// checkManualSendPlan holds a workspace's manual sends, across all its
// mailboxes, to the allowance its plan gives. The workspace lock keeps two
// mailboxes from both taking the last of it.
func checkManualSendPlan(ctx context.Context, tx pgx.Tx, task, org uuid.UUID, n, allowance int) error {
	if allowance <= 0 {
		return nil
	}
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1,274))`, org.String()); err != nil {
		return err
	}
	var used int
	err := tx.QueryRow(ctx, `SELECT COALESCE(SUM(GREATEST(1,cardinality(t.send_recipients))),0)
	 FROM tasks t JOIN email_accounts ea ON ea.id=t.email_account_id
	 WHERE ea.organization_id=$1 AND t.id<>$2 AND t.task_type='email'
	 AND t.send_reserved_at>NOW()-INTERVAL '24 hours' AND t.send_released_at IS NULL`, org, task).Scan(&used)
	if err != nil {
		return err
	}
	if used+n > allowance {
		return &ManualSendLimitError{Window: models.ManualSendWindowPlan, Limit: allowance}
	}
	return nil
}

// checkSendRecipients refuses a send to a suppressed recipient, naming the
// first one. A unibox forward is exempt: it relays mail already received to
// people the sender picked by hand, so it is not outreach.
func checkSendRecipients(ctx context.Context, tx pgx.Tx, task, org uuid.UUID, lane string, recipients []string) error {
	var match string
	err := tx.QueryRow(ctx, `SELECT r.recipient FROM unnest($2::text[]) WITH ORDINALITY r(recipient,i)
	 WHERE recipient_suppressed($1,r.recipient)
	 AND NOT ($4='email' AND EXISTS(SELECT 1 FROM email_tasks et WHERE et.task_id=$3
	   AND (et.forwarded_html<>'' OR et.forwarded_plain<>'' OR et.forward_thread_id IS NOT NULL)))
	 ORDER BY r.i LIMIT 1`, org, recipients, task, lane).Scan(&match)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	return &RecipientSuppressedError{Address: match}
}

// checkMailboxSendingPlan reads today's plan in the mailbox's current timezone, as the scheduler does, never the zone it was rolled in.
func checkMailboxSendingPlan(ctx context.Context, tx pgx.Tx, task, mailbox uuid.UUID) error {
	var allowed bool
	err := tx.QueryRow(ctx, `SELECT NOT COALESCE(b.enabled,false) OR (p.email_account_id IS NOT NULL
	 AND p.is_working_day
	 AND m.minute>=p.work_start_minute AND m.minute<p.work_end_minute
	 AND (p.lunch_start_minute IS NULL OR m.minute<p.lunch_start_minute OR m.minute>=p.lunch_end_minute)
	 AND (SELECT COUNT(*)<p.daily_limit AND COUNT(*) FILTER(WHERE t.completed_at>=date_trunc('hour',NOW() AT TIME ZONE z.zone) AT TIME ZONE z.zone)<p.hourly_limit
	 FROM tasks t WHERE t.email_account_id=ea.id AND t.id<>$2 AND t.task_type IN ('campaign','placement') AND `+taskConsumesSendBudget+`
	 AND (t.completed_at AT TIME ZONE z.zone)::date=p.plan_date AND `+taskDispatchedEmail+`))
	 FROM email_accounts ea JOIN organizations o ON o.id=ea.organization_id
	 CROSS JOIN LATERAL (SELECT COALESCE(NULLIF(ea.timezone,''),NULLIF(o.timezone,''),'UTC') AS zone) z
	 CROSS JOIN LATERAL (SELECT EXTRACT(EPOCH FROM (NOW() AT TIME ZONE z.zone)::time)/60 AS minute) m
	 LEFT JOIN email_account_behavior b ON b.email_account_id=ea.id
	 LEFT JOIN email_account_daily_plan p ON p.email_account_id=ea.id AND p.plan_date=(NOW() AT TIME ZONE z.zone)::date
	 WHERE ea.id=$1`, mailbox, task).Scan(&allowed)
	if err != nil {
		return err
	}
	if !allowed {
		return ErrMailboxSendingPlan
	}
	return nil
}

func checkCampaignReservation(ctx context.Context, tx pgx.Tx, task uuid.UUID) error {
	var campaign uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT campaign_id FROM campaign_tasks WHERE task_id=$1`, task).Scan(&campaign); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1,272))`, campaign.String()); err != nil {
		return err
	}
	var allowed, capacity, skipped bool
	err := tx.QueryRow(ctx, `SELECT c.status='active' AND (c.end_date IS NULL OR c.end_date>=NOW())
	 AND NOT recipient_suppressed(c.organization_id,contact.email) AND contact.subscribed IS DISTINCT FROM false
	 AND NOT EXISTS(SELECT 1 FROM campaign_leads h WHERE h.campaign_id=c.id AND h.contact_id=ct.contact_id AND h.paused_at IS NOT NULL AND (h.paused_until IS NULL OR h.paused_until>NOW()))
	 AND NOT EXISTS(SELECT 1 FROM campaign_leads recovery WHERE recovery.campaign_id=c.id AND recovery.contact_id=ct.contact_id AND recovery.send_outcome_pending_at IS NOT NULL)
	 AND c.organization_id=ea.organization_id AND contact.organization_id=c.organization_id
	 AND EXISTS(SELECT 1 FROM campaign_contact_progress p WHERE p.campaign_id=c.id AND p.contact_id=ct.contact_id AND p.sequence_id=ct.sequence_id AND p.dispatch_task_id=t.id),
	 c.daily_limit<=0 OR (SELECT COUNT(*) FROM tasks t JOIN campaign_tasks sent ON sent.task_id=t.id
	 WHERE sent.campaign_id=c.id AND t.email_account_id=ea.id AND t.id<>ct.task_id AND `+campaignSendToday+`)<c.daily_limit,
	 EXISTS(SELECT 1 FROM campaigns sk JOIN contacts c ON c.id=ct.contact_id WHERE sk.id=ct.campaign_id AND `+recipientSkipped("sk")+`)
	 FROM campaign_tasks ct JOIN tasks t ON t.id=ct.task_id JOIN email_accounts ea ON ea.id=t.email_account_id JOIN campaigns c ON c.id=ct.campaign_id JOIN contacts contact ON contact.id=ct.contact_id WHERE ct.task_id=$1`, task).Scan(&allowed, &capacity, &skipped)
	if err != nil {
		return err
	}
	if !allowed {
		return ErrSendAdmissionDenied
	}
	if skipped {
		return ErrProviderSkipped
	}
	if !capacity {
		return ErrCampaignDailyLimit
	}
	return nil
}

func (r *taskRepository) InspectOutbound(ctx context.Context, task, mailbox, worker uuid.UUID, withBody bool) (*WarmupDispatchState, error) {
	var nonce *uuid.UUID
	var started *time.Time
	var released bool
	var cancelled bool
	var raw []byte
	var org *uuid.UUID
	var recipients []string
	var body []byte
	err := r.db.QueryRow(ctx, `SELECT t.send_executor_nonce,t.send_executor_started_at,t.send_executor_result,
		t.send_released_at IS NOT NULL,t.status='cancelled' OR t.campaign_send_isolated_at IS NOT NULL,ea.organization_id,t.send_recipients,
		CASE WHEN $4 AND ea.worker_id=$3 AND t.status='completed' AND t.campaign_send_isolated_at IS NULL
			AND t.send_executor_started_at IS NULL AND t.send_released_at IS NULL AND t.send_result_applied_at IS NULL THEN (
			SELECT b.payload FROM outbound_message_bodies b
			WHERE b.task_id=t.id AND b.nonce=t.send_executor_nonce AND b.email_id=ea.id AND b.organization_id=ea.organization_id
		) END
		FROM tasks t JOIN email_accounts ea ON ea.id=t.email_account_id
		WHERE t.id=$1 AND t.email_account_id=$2 AND (t.send_executor_nonce IS NULL OR t.send_executor_worker=$3)`,
		task, mailbox, worker, withBody).Scan(&nonce, &started, &raw, &released, &cancelled, &org, &recipients, &body)
	if errors.Is(err, pgx.ErrNoRows) {
		return &WarmupDispatchState{State: "denied"}, nil
	}
	if err != nil {
		return nil, err
	}
	if cancelled || released {
		return &WarmupDispatchState{State: "denied"}, nil
	}
	if nonce == nil {
		return &WarmupDispatchState{State: "legacy"}, nil
	}
	if len(raw) > 0 {
		var result models.SendEmailResult
		if err = json.Unmarshal(raw, &result); err != nil {
			return nil, err
		}
		return &WarmupDispatchState{State: "finished", Result: &result}, nil
	}
	if started != nil {
		return &WarmupDispatchState{State: "started"}, nil
	}
	return &WarmupDispatchState{State: "authorized", OrganizationID: org, Recipients: recipients, Body: body}, nil
}

func (r *taskRepository) BeginOutbound(ctx context.Context, task, mailbox, worker, nonce uuid.UUID) (*WarmupDispatchState, error) {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return nil, err
	}
	defer tx.Rollback(ctx)
	if err = lockSend(ctx, tx, task, mailbox); err != nil {
		return nil, err
	}
	var org uuid.UUID
	var provider string
	var recipients []string
	var current *uuid.UUID
	var started *time.Time
	err = tx.QueryRow(ctx, `SELECT ea.organization_id,ea.provider::text,t.send_recipients,t.send_executor_nonce,t.send_executor_started_at FROM tasks t JOIN email_accounts ea ON ea.id=t.email_account_id
	 WHERE t.id=$1 AND ea.id=$2 AND t.send_executor_worker=$3 AND t.send_released_at IS NULL FOR UPDATE OF t`, task, mailbox, worker).Scan(&org, &provider, &recipients, &current, &started)
	if err != nil {
		return nil, err
	}
	if current == nil || *current != nonce {
		return &WarmupDispatchState{State: "denied"}, nil
	}
	if started != nil {
		if err = tx.Commit(ctx); err != nil {
			return nil, err
		}
		return r.InspectOutbound(ctx, task, mailbox, worker, false)
	}
	lane, err := sendAuthority(ctx, tx, task, mailbox, org, worker, provider, true)
	if err == nil {
		err = checkSendRecipients(ctx, tx, task, org, lane, recipients)
	}
	if err == nil && lane == "placement" {
		err = checkManagedPlacement(ctx, tx, task, mailbox, org, recipients, true)
	}
	if err == nil && lane == "campaign" {
		err = checkCampaignReservation(ctx, tx, task)
	}
	if err == nil && lane == "campaign" {
		err = checkMailboxSendingPlan(ctx, tx, task, mailbox)
	}
	if err != nil {
		if !errors.Is(err, ErrSendAdmissionDenied) {
			return nil, err
		}
		reason := err
		if err = tx.Commit(ctx); err != nil {
			return nil, err
		}
		if err = r.cancelOutbound(ctx, task, mailbox, worker, nonce, reason); err != nil {
			return nil, err
		}
		return &WarmupDispatchState{State: "denied"}, nil
	}
	if lane == "warmup" {
		var allowed bool
		err = tx.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM warmup_pool_participants wpp JOIN email_accounts ea ON ea.id=wpp.email_account_id WHERE ea.id=$2 AND wpp.participant_role='sender_receiver' AND `+testSenderSQL+` AND `+poolEligibleSQL+`)
		AND EXISTS(SELECT 1 FROM warmup_tokens wt JOIN email_accounts ea ON ea.id=wt.recipient_account_id JOIN warmup_pool_participants wpp ON wpp.email_account_id=ea.id WHERE wt.task_id=$1 AND `+partnerEligibleSQL+`)`, task, mailbox).Scan(&allowed)
		if err != nil {
			return nil, err
		}
		if !allowed {
			if err = tx.Commit(ctx); err != nil {
				return nil, err
			}
			if err = r.CancelOutbound(ctx, task, mailbox, worker, nonce, nil); err != nil {
				return nil, err
			}
			return &WarmupDispatchState{State: "denied"}, nil
		}
		if err := stampFirstConversation(ctx, tx, task, mailbox); err != nil {
			return nil, err
		}
		tag, err := tx.Exec(ctx, `UPDATE warmup_tasks SET dispatch_started_at=NOW() WHERE task_id=$1 AND dispatch_nonce=$2
		 AND dispatch_worker_id=$3 AND dispatch_started_at IS NULL AND dispatch_result IS NULL`, task, nonce, worker)
		if err != nil {
			return nil, err
		}
		if tag.RowsAffected() != 1 {
			return &WarmupDispatchState{State: "denied"}, nil
		}
	}
	_, err = tx.Exec(ctx, `UPDATE tasks SET send_executor_started_at=NOW() WHERE id=$1`, task)
	if err != nil {
		return nil, err
	}
	if _, err = tx.Exec(ctx, `INSERT INTO outbound_attempts(nonce,task_id,email_account_id,provider,attempted_at,recipient_count) VALUES($1,$2,$3,$4,NOW(),$5)`, nonce, task, mailbox, provider, len(recipients)); err != nil {
		return nil, err
	}
	if err = tx.Commit(ctx); err != nil {
		return nil, err
	}
	return &WarmupDispatchState{State: "execute"}, nil
}

func (r *taskRepository) FinishOutbound(ctx context.Context, task, mailbox, worker uuid.UUID, result models.SendEmailResult) error {
	if result.TaskID != task {
		return errors.New("dispatch task mismatch")
	}
	raw, err := json.Marshal(result)
	if err != nil {
		return err
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if _, err = tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1,268))`, task.String()); err != nil {
		return err
	}
	var previous []byte
	err = tx.QueryRow(ctx, `SELECT send_executor_result FROM tasks WHERE id=$1 AND email_account_id=$2 AND send_executor_worker=$3 AND send_executor_started_at IS NOT NULL FOR UPDATE`, task, mailbox, worker).Scan(&previous)
	if err != nil {
		return err
	}
	if len(previous) > 0 {
		var recorded models.SendEmailResult
		if json.Unmarshal(previous, &recorded) != nil || recorded.TaskID != task {
			return errors.New("invalid stored dispatch result")
		}
		canonical, _ := json.Marshal(recorded)
		if string(canonical) == string(raw) {
			return nil
		}
		if resultState(recorded) != "unknown" || resultState(result) == "unknown" {
			return errors.New("conflicting dispatch result")
		}
	}
	if _, err = tx.Exec(ctx, `UPDATE tasks SET send_executor_result=$2 WHERE id=$1`, task, raw); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

func (r *taskRepository) CancelOutbound(ctx context.Context, task, mailbox, worker, nonce uuid.UUID, reason error) error {
	return r.cancelOutbound(ctx, task, mailbox, worker, nonce, reason)
}

func (r *taskRepository) cancelOutbound(ctx context.Context, task, mailbox, worker, nonce uuid.UUID, reason error) error {
	_, err := r.releaseOutbound(ctx, task, mailbox, worker, nonce, reason)
	return err
}

// releaseOutbound walks back a reservation that never started and returns its task type, or "" when there was none to release.
func (r *taskRepository) releaseOutbound(ctx context.Context, task, mailbox, worker, nonce uuid.UUID, reason error) (string, error) {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return "", err
	}
	defer tx.Rollback(ctx)
	if err = lockSend(ctx, tx, task, mailbox); err != nil {
		return "", err
	}
	var lane string
	err = tx.QueryRow(ctx, `UPDATE tasks SET send_released_at=NOW(),send_result_state='failed',send_result_applied_at=NOW(),status='cancelled',
	 send_recipients=CASE WHEN task_type='placement' AND EXISTS (
	   SELECT 1 FROM placement_results pr JOIN placement_tests pt ON pt.id=pr.test_id
	   WHERE pr.task_id=tasks.id AND pt.panel='managed') THEN NULL ELSE send_recipients END
	 WHERE id=$1 AND email_account_id=$2 AND send_executor_worker=$3 AND send_executor_nonce=$4 AND send_executor_started_at IS NULL AND send_released_at IS NULL
	 AND (task_type<>'warmup' OR EXISTS(SELECT 1 FROM warmup_tasks w WHERE w.task_id=tasks.id AND w.dispatch_nonce=$4
	 AND w.dispatch_worker_id=$3 AND w.dispatch_started_at IS NULL AND w.dispatch_result IS NULL)) RETURNING task_type`, task, mailbox, worker, nonce).Scan(&lane)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	if lane == "campaign" {
		var c, contact, sequence uuid.UUID
		var newLead bool
		// The step's own stamp is excluded: it is about to be cleared.
		err = tx.QueryRow(ctx, `SELECT ct.campaign_id,ct.contact_id,ct.sequence_id,NOT EXISTS(SELECT 1 FROM campaign_contact_progress p WHERE p.campaign_id=ct.campaign_id AND p.contact_id=ct.contact_id AND p.sequence_id<>ct.sequence_id AND p.sent_at IS NOT NULL) FROM campaign_tasks ct WHERE ct.task_id=$1`, task).Scan(&c, &contact, &sequence, &newLead)
		if err != nil {
			return "", err
		}
		// Whether the campaign task already recorded this send as sent, read before the walk-back clears it.
		var recordedSent bool
		if err = tx.QueryRow(ctx, `SELECT sent_at IS NOT NULL FROM campaign_contact_progress WHERE campaign_id=$1 AND contact_id=$2 AND sequence_id=$3 AND dispatch_task_id=$4 FOR UPDATE`,
			c, contact, sequence, task).Scan(&recordedSent); err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return "", err
		}
		// The executor never started, so nothing left: the step goes back whole, sent stamp included.
		inner := context.WithValue(ctx, sendResultKey{}, sendResultContext{tx: tx, taskID: task})
		var walked bool
		walked, err = (&campaignProgressRepository{db: r.db}).releaseUnstartedSend(inner, c, contact, sequence, newLead)
		if err != nil {
			return "", err
		}
		if walked {
			if err = logReleasedCampaignSend(ctx, tx, task, mailbox, c, contact, sequence, reason, recordedSent); err != nil {
				return "", err
			}
		}
	}
	if lane == "warmup" {
		if err = refundWarmupCharge(ctx, tx, task, mailbox); err != nil {
			return "", err
		}
		if _, err = tx.Exec(ctx, `DELETE FROM warmup_tokens WHERE task_id=$1`, task); err != nil {
			return "", err
		}
	}
	if lane == "email" {
		// The outcome is known now: nothing was sent.
		if err = resolveSendDeadLetter(ctx, tx, task); err != nil {
			return "", err
		}
	}
	if lane == "placement" {
		if _, err = tx.Exec(ctx, `UPDATE placement_results pr SET folder='failed',error='The test could no longer be sent',detected_at=NOW()
		WHERE pr.task_id=$1 AND pr.folder='pending' AND EXISTS (SELECT 1 FROM managed_placement_assignments m WHERE m.result_id=pr.id)`, task); err != nil {
			return "", err
		}
	}
	if err = refreshUnknownSendHold(ctx, tx, mailbox, task); err != nil {
		return "", err
	}
	return lane, tx.Commit(ctx)
}

// logReleasedCampaignSend reopens the campaign and records why a walked-back step did not go out.
func logReleasedCampaignSend(ctx context.Context, tx pgx.Tx, task, mailbox, campaign, contact, sequence uuid.UUID, reason error, recordedSent bool) error {
	// The row lock orders this release against MarkCompleted: a completion that
	// commits first is reopened here, one that waits sees this walk-back.
	if _, err := tx.Exec(ctx, `SELECT 1 FROM campaigns WHERE id=$1 FOR NO KEY UPDATE`, campaign); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `UPDATE campaigns SET status='active',last_status_change_at=NOW(),updated_at=NOW() WHERE id=$1 AND status='completed'`, campaign); err != nil {
		return err
	}
	// A release with no admission reason (unknown-send recovery) is a send that never started.
	if !errors.Is(reason, ErrSendAdmissionDenied) && !errors.Is(reason, ErrSendNotStarted) {
		reason = ErrSendNotStarted
	}
	title := "Send admission denied"
	if errors.Is(reason, ErrSendNotStarted) {
		title = "Send released before it started"
	}
	if _, err := tx.Exec(ctx, `INSERT INTO task_failures(task_id,title,message) VALUES($1,$2,$3)
	 ON CONFLICT(task_id) DO UPDATE SET title=EXCLUDED.title,message=EXCLUDED.message`, task, title, reason.Error()); err != nil {
		return err
	}
	code := SendAdmissionCode(reason)
	metadata := map[string]any{"level": "error", "code": code, "contact_id": contact.String(), "sequence_id": sequence.String(), "account_id": mailbox.String(), "task_id": task.String(), "error": reason.Error(), "will_retry": true}
	eventType, msg := "email_failed", models.AdmissionDeniedLogPrefix+", will retry: "+reason.Error()
	// Nothing left Warmbly and the send is retried, so a postponement is not something to act on.
	var recipient string
	if err := tx.QueryRow(ctx, `SELECT email FROM contacts WHERE id=$1`, contact).Scan(&recipient); err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	if recipient == "" {
		recipient = "the recipient"
	}
	if deferred, ok := models.AdmissionDeferredMessage(recipient, code); ok {
		eventType, msg = "email_deferred", deferred
		metadata["level"] = "info"
	}
	if recordedSent {
		msg += " " + models.ReleasedAfterSentNote
		metadata["recorded_sent"] = true
	}
	_, err := tx.Exec(ctx, `INSERT INTO campaign_logs(campaign_id,event_type,message,metadata) VALUES($1,$2,$3,$4)`, campaign, eventType, msg, metadata)
	return err
}

func checkWarmupRecipientReservation(ctx context.Context, tx pgx.Tx, task, sender uuid.UUID) error {
	var recipient uuid.UUID
	var pool string
	var reply bool
	if err := tx.QueryRow(ctx, `SELECT wt.recipient_account_id,wp.pool_type,COALESCE(w.parent_task_id IS NOT NULL,false) FROM warmup_tokens wt JOIN warmup_pool_participants wpp ON wpp.email_account_id=wt.sender_account_id JOIN warmup_pools wp ON wp.id=wpp.pool_id LEFT JOIN warmup_tasks w ON w.task_id=wt.task_id WHERE wt.task_id=$1 AND wt.sender_account_id=$2`, task, sender).Scan(&recipient, &pool, &reply); err != nil {
		return err
	}
	if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1,273))`, recipient.String()); err != nil {
		return err
	}
	var receiving bool
	if err := tx.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM email_accounts ea JOIN warmup_pool_participants wpp ON wpp.email_account_id=ea.id WHERE ea.id=$1 AND `+partnerEligibleSQL+`)`, recipient).Scan(&receiving); err != nil {
		return err
	}
	if !receiving {
		return ErrSendAdmissionDenied
	}
	// A reply answers mail the recipient sent, so its own sending bounds it; the cap and tier shares hold back new threads.
	if reply {
		return nil
	}
	var allowed bool
	// The send's own token is already counted, so it needs no extra room.
	err := tx.QueryRow(ctx, warmupInboxRoomSQL, recipient, inboundSharePercent(pool)).Scan(&allowed)
	if err != nil {
		return err
	}
	if !allowed {
		return ErrSendAdmissionDenied
	}
	return nil
}

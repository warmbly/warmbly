package emailsend

import (
	"context"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/app/dailythrottle"
	"github.com/warmbly/warmbly/internal/app/feature"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/mailhtml"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/scheduler"
	"github.com/warmbly/warmbly/internal/tasks"
	"github.com/warmbly/warmbly/internal/tasks/proto"
	"github.com/warmbly/warmbly/internal/tasksched"
)

// MaxScheduleHorizon caps how far in the future a send can be queued.
// GCP Cloud Tasks rejects anything > 30 days; we leave a day of
// headroom so clock skew between us and Google doesn't bite at the
// boundary.
const MaxScheduleHorizon = 29 * 24 * time.Hour

type SendEmailRequest struct {
	AutomaticReply *repository.AutomaticReplyClaim `json:"-"`
	To             []string                        `json:"to" binding:"required"`
	CC             []string                        `json:"cc"`
	BCC            []string                        `json:"bcc"`
	Subject        string                          `json:"subject" binding:"required"`
	BodyHTML       string                          `json:"body_html"`
	BodyPlain      string                          `json:"body_plain"`
	InReplyTo      []string                        `json:"in_reply_to"`
	ThreadID       string                          `json:"thread_id"`
	// SendMode picks the schedule strategy:
	//   "instant" → enqueue immediately (default)
	//   "smart"   → next gap in the per-mailbox scheduler
	//   "scheduled" → use ScheduledAt verbatim (must be in the future)
	SendMode    string     `json:"send_mode"`
	ScheduledAt *time.Time `json:"scheduled_at,omitempty"`
	// Forward is the stored message this send forwards, carried under the
	// body and signature. The caller has already checked it is the org's.
	Forward *models.ForwardedMessage `json:"-"`
	// Quote is the stored message this reply quotes under the body and
	// signature. Ignored on a forward. The caller has already checked it is the org's.
	Quote        *models.ForwardedMessage     `json:"-"`
	QuoteHistory []models.ReplyHistoryMessage `json:"-"`
	// AttachmentIDs are the organization's unibox attachments the send carries.
	AttachmentIDs []uuid.UUID `json:"-"`
}

type SendEmailResponse struct {
	TaskID      uuid.UUID `json:"task_id"`
	ScheduledAt time.Time `json:"scheduled_at"`
	SendMode    string    `json:"send_mode"`
}

type EmailSendService interface {
	// A scheduling error after persistence returns the saved task ID so a caller can cancel it before retrying.
	SendEmail(ctx context.Context, userID, orgID, accountID uuid.UUID, req *SendEmailRequest) (*SendEmailResponse, *errx.Error)
}

type emailSendService struct {
	taskRepo      repository.TaskRepository
	emailRepo     repository.EmailRepository
	userRepo      repository.UserRepository
	scheduler     scheduler.SchedulerService
	tasksClient   tasksched.Scheduler
	featureGate   feature.FeatureGateService
	dailyThrottle dailythrottle.Service
	// orgRiskRepo stops a suspended workspace sending. Optional/nil-safe: no
	// repository means no organization is ever gated on risk.
	orgRiskRepo repository.OrgRiskRepository
	// trackedLinkRepo stores the click tickets a tracked direct send mints.
	// Optional: without it the pixel still goes on and links ship untouched.
	trackedLinkRepo repository.TrackedLinkRepository
	// replyObserver hears about queued replies in an inbox thread. Optional.
	replyObserver ReplyObserver
	// threadDrafts resolves the agent's pending draft on a thread a reply was queued into. Optional.
	threadDrafts ThreadDraftSettler
	// suppression refuses a suppressed recipient before the send is queued.
	// Optional: admission still refuses it at send time.
	suppression SuppressionLookup
	// attachments resolves the files a send names. Optional: without it a send
	// that names any is refused.
	attachments AttachmentLookup
}

// AttachmentLookup returns the organization's unibox attachments among ids.
type AttachmentLookup interface {
	ListByIDs(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) ([]models.UniboxAttachment, error)
}

// WireAttachments attaches the unibox attachment store.
func (s *emailSendService) WireAttachments(l AttachmentLookup) {
	s.attachments = l
}

// AttachmentsAware is the optional capability the caller uses to attach it.
type AttachmentsAware interface {
	WireAttachments(l AttachmentLookup)
}

// SuppressionLookup returns the suppression entry a recipient matches, or nil.
type SuppressionLookup interface {
	IsRecipientSuppressed(ctx context.Context, organizationID uuid.UUID, email string) (*models.SuppressedRecipient, error)
}

// WireSuppression attaches the workspace suppression list.
func (s *emailSendService) WireSuppression(l SuppressionLookup) {
	s.suppression = l
}

// SuppressionAware is the optional capability the caller uses to attach it.
type SuppressionAware interface {
	WireSuppression(l SuppressionLookup)
}

// ReplyObserver is told about a reply queued into an existing inbox thread,
// after the send task is stored. It must not block.
type ReplyObserver interface {
	ReplyQueued(ctx context.Context, orgID, userID uuid.UUID, threadID, bodyPlain string, scheduledAt time.Time)
}

// ReplyObserverAware is the optional capability the caller uses to attach one.
type ReplyObserverAware interface {
	WireReplyObserver(o ReplyObserver)
}

// WireReplyObserver attaches the reply observer (the Slack inbox mirror).
func (s *emailSendService) WireReplyObserver(o ReplyObserver) {
	s.replyObserver = o
}

// ThreadDraftSettler resolves the pending agent draft on a thread once a reply on it is
// queued, so no draft stays pending for a conversation already answered. It must not block.
// attachmentIDs are the files the reply carries. reviewed is the pending draft id the sender
// was shown (uuid.Nil when none), or nil when the send path does not record one.
type ThreadDraftSettler interface {
	SettleThreadDraft(ctx context.Context, orgID, userID uuid.UUID, threadID, bodyPlain string, attachmentIDs []uuid.UUID, reviewed *uuid.UUID)
}

type reviewedDraftKey struct{}

// WithReviewedDraft records the thread's pending draft id that the sender's
// form was opened against (uuid.Nil when none was pending). Settlement then
// leaves a draft whose files were added after that alone, so files nobody
// reviewed are neither approved away nor discarded.
func WithReviewedDraft(ctx context.Context, draftID uuid.UUID) context.Context {
	return context.WithValue(ctx, reviewedDraftKey{}, draftID)
}

// reviewedDraft returns the id WithReviewedDraft recorded, or nil.
func reviewedDraft(ctx context.Context) *uuid.UUID {
	if id, ok := ctx.Value(reviewedDraftKey{}).(uuid.UUID); ok {
		return &id
	}
	return nil
}

// ThreadDraftsAware is the optional capability the caller uses to attach one.
type ThreadDraftsAware interface {
	WireThreadDrafts(s ThreadDraftSettler)
}

// WireThreadDrafts attaches the agent-draft settler.
func (s *emailSendService) WireThreadDrafts(d ThreadDraftSettler) {
	s.threadDrafts = d
}

// WireTrackedLinks attaches the click-ticket store. Off the constructor for the
// same reason as org risk: the service stays constructible without it.
func (s *emailSendService) WireTrackedLinks(r repository.TrackedLinkRepository) {
	s.trackedLinkRepo = r
}

// TrackedLinksAware is the optional capability the caller uses to attach the
// click-ticket store.
type TrackedLinksAware interface {
	WireTrackedLinks(r repository.TrackedLinkRepository)
}

// WireOrgRisk attaches the organization risk posture. Kept off the constructor
// so the service stays constructible where risk is not wired.
func (s *emailSendService) WireOrgRisk(r repository.OrgRiskRepository) {
	s.orgRiskRepo = r
}

// OrgRiskAware is the optional capability the caller uses to attach org risk.
type OrgRiskAware interface {
	WireOrgRisk(r repository.OrgRiskRepository)
}

func NewService(
	taskRepo repository.TaskRepository,
	emailRepo repository.EmailRepository,
	userRepo repository.UserRepository,
	scheduler scheduler.SchedulerService,
	tasksClient tasksched.Scheduler,
	featureGate feature.FeatureGateService,
	dailyThrottle dailythrottle.Service,
) EmailSendService {
	return &emailSendService{
		taskRepo:      taskRepo,
		emailRepo:     emailRepo,
		userRepo:      userRepo,
		scheduler:     scheduler,
		tasksClient:   tasksClient,
		featureGate:   featureGate,
		dailyThrottle: dailyThrottle,
	}
}

func (s *emailSendService) SendEmail(ctx context.Context, userID, orgID, accountID uuid.UUID, req *SendEmailRequest) (*SendEmailResponse, *errx.Error) {
	if xerr := checkHeaderValues(req); xerr != nil {
		return nil, xerr
	}

	// Ban-scope enforcement (migration 000045). Block outbound send
	// when the admin set BanScopeSend, even if the user can otherwise
	// log in and inspect their account.
	if s.userRepo != nil {
		scope, scopeErr := s.userRepo.GetBanState(ctx, userID)
		if scopeErr != nil {
			// A ban state that cannot be read refuses the send.
			errs.CaptureException(scopeErr)
			return nil, errx.InternalError()
		}
		if models.BanScope(scope).Has(models.BanScopeSend) {
			return nil, errx.ErrAccountSendingSuspended
		}
	}

	// The organization's own posture, which is a different subject from the
	// user's ban: a suspended workspace stops sending even for members who are
	// not themselves banned.
	if s.orgRiskRepo != nil {
		states, err := s.orgRiskRepo.GetOrgRiskStates(ctx, []uuid.UUID{orgID})
		if err != nil {
			errs.CaptureException(err)
			return nil, errx.InternalError()
		}
		if states[orgID].BlocksSending() {
			return nil, errx.ErrWorkspaceSendingSuspended
		}
	}

	// GetByID is unscoped (the org-scoped Get omits worker_id, which the
	// send needs), so the tenant check lives here: a foreign mailbox id is
	// indistinguishable from a missing one.
	account, xerr := s.emailRepo.GetByID(ctx, accountID)
	if xerr != nil {
		return nil, xerr
	}
	if account == nil || account.OrganizationID == nil || *account.OrganizationID != orgID {
		return nil, errx.New(errx.NotFound, "email account not found")
	}

	// Check CanUseUnibox feature gate
	if s.featureGate != nil {
		canUse, _ := s.featureGate.CanUseUnibox(ctx, orgID)
		if !canUse {
			return nil, errx.New(errx.Forbidden, "Unibox requires an active trial or paid subscription")
		}
	}

	if xerr := s.checkSuppression(ctx, orgID, req); xerr != nil {
		return nil, xerr
	}

	attachmentIDs, xerr := s.checkAttachments(ctx, orgID, req.AttachmentIDs)
	if xerr != nil {
		return nil, xerr
	}

	// Determine send mode and schedule time
	sendMode := req.SendMode
	if sendMode == "" {
		sendMode = "instant"
	}

	// Explicit scheduled_at takes precedence — the user picked a
	// concrete time, honour it.
	if req.ScheduledAt != nil {
		sendMode = "scheduled"
	}

	var scheduledAt time.Time
	switch sendMode {
	case "scheduled":
		scheduledAt = req.ScheduledAt.UTC()
		now := time.Now()
		// Lead-time grace so a request that takes a few hundred ms
		// over the wire doesn't fail when the user picked "in 1 min"
		// exactly.
		if scheduledAt.Before(now.Add(5 * time.Second)) {
			return nil, errx.New(errx.BadRequest, "scheduled_at must be in the future")
		}
		// GCP Cloud Tasks rejects schedules > 30 days; cap at 29 to
		// leave headroom for clock skew between us and Google.
		if scheduledAt.After(now.Add(MaxScheduleHorizon)) {
			return nil, errx.New(errx.BadRequest, "scheduled_at is too far in the future (max 29 days)")
		}
		// Two-layer protection for scheduled sends:
		//
		// Layer 1 (daily rate) — DailyThrottleNewScheduledSends is the
		// real defense against scripted abuse. A loop queueing 100K
		// schedules in a minute trips this in seconds. Cheap atomic
		// Redis INCR; checked first because it's faster than a SELECT
		// COUNT and rejects bursts before they touch the DB.
		//
		// Layer 2 (pending-count) — MaxPendingScheduledSendsPerOrg
		// bounds total queued state, so the DB doesn't accumulate
		// terabytes of pending message bodies even from a user who
		// schedules slowly over months.
		//
		// Both layers are generous enough that no human-driven volume
		// hits them; they exist for abuse posture, not user discipline.
		if s.dailyThrottle != nil {
			if xerr := s.dailyThrottle.CheckAndIncrement(
				ctx, userID,
				dailythrottle.ResourceScheduledSend,
				config.DailyThrottleNewScheduledSends,
			); xerr != nil {
				return nil, errx.New(errx.TooManyRequests, fmt.Sprintf(
					"you've scheduled %d sends in the last 24 hours (max %d). Wait a bit before adding more.",
					config.DailyThrottleNewScheduledSends, config.DailyThrottleNewScheduledSends,
				))
			}
		}
		if s.taskRepo != nil {
			pending, perr := s.taskRepo.CountScheduledInOrg(ctx, orgID)
			if perr == nil && pending >= int64(config.MaxPendingScheduledSendsPerOrg) {
				return nil, errx.New(errx.TooManyRequests, fmt.Sprintf(
					"this workspace has %d scheduled sends queued (max %d). Cancel some from the Scheduled view before adding more.",
					pending, config.MaxPendingScheduledSendsPerOrg,
				))
			}
		}
	case "smart":
		nextTime, err := s.scheduler.CalculateNextEmailTime(ctx, accountID)
		if err != nil {
			scheduledAt = time.Now()
			sendMode = "instant"
		} else {
			scheduledAt = nextTime
		}
	default:
		sendMode = "instant"
		scheduledAt = time.Now()
	}

	// Undo send: instant sends are queued a short window into the
	// future so the user can still cancel them through the existing
	// DELETE /unibox/scheduled/:task_id path. Clamped to the config
	// bounds so a bad DB value can never park a send for hours.
	if sendMode == "instant" {
		secs := config.UndoSendSecondsDefault
		if s.userRepo != nil {
			if v, err := s.userRepo.GetUndoSendSeconds(ctx, userID); err == nil {
				secs = v
			}
		}
		secs = min(max(secs, config.UndoSendSecondsMin), config.UndoSendSecondsMax)
		scheduledAt = time.Now().Add(time.Duration(secs) * time.Second)
	}

	// Create task + email_task records
	taskID := uuid.New()
	task := &repository.Task{
		ID:             taskID,
		TaskType:       "email",
		EmailAccountID: accountID,
		Status:         "pending",
		ScheduledAt:    &scheduledAt,
	}

	// A forward starts a new conversation on the wire and is only filed into the
	// one it was forwarded from inside Unibox.
	var threadID, forwardThreadID *string
	if req.Forward != nil {
		if req.Forward.ThreadID != "" {
			forwardThreadID = &req.Forward.ThreadID
		}
	} else if req.ThreadID != "" {
		threadID = &req.ThreadID
	}

	bodyHTML, bodyPlain := req.BodyHTML, req.BodyPlain
	// An HTML-only body still ships a text part, rendered from the HTML.
	if strings.TrimSpace(bodyPlain) == "" && mailhtml.HasContent(bodyHTML) {
		bodyPlain = mailhtml.ToPlainText(bodyHTML)
	}
	var forwardedHTML, forwardedPlain string
	if req.Forward != nil {
		forwardedHTML, forwardedPlain = renderForwarded(req.Forward, mailboxLocation(account))
		forwardedHTML, forwardedPlain = s.untrackForwarded(ctx, orgID, forwardedHTML, forwardedPlain)
		bodyHTML, bodyPlain = forwardNote(bodyHTML, bodyPlain)
	}
	var quotedHTML, quotedPlain string
	if req.Quote != nil && req.Forward == nil {
		quotedHTML, quotedPlain = renderQuoted(req.Quote, req.QuoteHistory, mailboxLocation(account))
		quotedHTML, quotedPlain = s.untrackForwarded(ctx, orgID, quotedHTML, quotedPlain)
		bodyHTML, bodyPlain = forwardNote(bodyHTML, bodyPlain)
	}

	// Only the note is tracked: the forwarded or quoted message's links are someone else's.
	bodyHTML, tracked := s.applyDirectTracking(ctx, account, taskID, bodyHTML, bodyHTML != "" || forwardedHTML != "" || quotedHTML != "")

	emailTask := &repository.EmailTask{
		AutomaticReply:  req.AutomaticReply,
		TaskID:          taskID,
		To:              req.To,
		CC:              req.CC,
		BCC:             req.BCC,
		InReplyTo:       req.InReplyTo,
		Subject:         req.Subject,
		Body:            bodyPlain,
		BodyHTML:        bodyHTML,
		BodyPlain:       bodyPlain,
		ThreadID:        threadID,
		SendMode:        sendMode,
		Encrypted:       false,
		Tracked:         tracked,
		ForwardedHTML:   forwardedHTML,
		ForwardedPlain:  forwardedPlain,
		ForwardThreadID: forwardThreadID,
		QuotedHTML:      quotedHTML,
		QuotedPlain:     quotedPlain,
		AttachmentIDs:   attachmentIDs,
	}

	if err := s.taskRepo.CreateEmailTaskFull(ctx, task, emailTask); err != nil {
		return nil, errx.InternalError()
	}
	saved := &SendEmailResponse{TaskID: taskID, ScheduledAt: scheduledAt, SendMode: sendMode}

	// Create GCP Cloud Task (if client available)
	if s.tasksClient != nil {
		processTask := &proto.ProcessTask{
			TaskId: taskID.String(),
		}

		cloudTaskName, err := s.tasksClient.CreateTask(ctx, processTask, scheduledAt)
		if err != nil {
			return saved, errx.InternalError()
		}

		// Update task with cloud task name
		if err := s.taskRepo.UpdateTaskScheduledAt(ctx, taskID, scheduledAt, cloudTaskName); err != nil {
			// Non-fatal, task is already created
		}
	}

	if s.threadDrafts != nil && req.ThreadID != "" && req.Forward == nil {
		s.threadDrafts.SettleThreadDraft(ctx, orgID, userID, req.ThreadID, bodyPlain, attachmentIDs, reviewedDraft(ctx))
	}
	if s.replyObserver != nil && req.ThreadID != "" && req.Forward == nil {
		s.replyObserver.ReplyQueued(ctx, orgID, userID, req.ThreadID, bodyPlain, scheduledAt)
	}

	return saved, nil
}

// applyDirectTracking adds the open pixel and click tickets to a hand-written
// send, when the sending mailbox has opted in. Returns the body to send and
// whether anything was actually injected. htmlPart says the send carries an
// HTML part at all; a plain-text send must not gain one just for a pixel.
//
// Unlike a campaign, a direct send has no contact or sequence, so clicks are
// counted on the send itself rather than written to email_link_clicks. The
// tickets still need a row to resolve against, minted with a nil campaign id;
// tracked_links carries no foreign key on that column.
func (s *emailSendService) applyDirectTracking(ctx context.Context, account *models.Email, taskID uuid.UUID, bodyHTML string, htmlPart bool) (string, bool) {
	if account == nil || !account.TrackDirectMail || !htmlPart {
		return bodyHTML, false
	}
	host := tasks.MailboxTrackingHost(account)
	if host == "" {
		// No tracking host on this install: a pixel would point nowhere and
		// every wrapped link would 404. Send it clean.
		return bodyHTML, false
	}

	body := tasks.AddOpenTrackingPixel(bodyHTML, taskID, host)

	if s.trackedLinkRepo != nil {
		wrapped, links := tasks.TrackLinks(body, tasks.LinkTracking{
			TaskID:         taskID,
			TrackingDomain: host,
			Wrap:           true,
		})
		if len(links) == 0 {
			body = wrapped
		} else if err := s.trackedLinkRepo.CreateBatch(ctx, links); err != nil {
			// Same posture as the campaign path: working links beat tickets
			// that would 404. The pixel is unaffected.
			log.Warn().Err(err).Str("task_id", taskID.String()).Msg("failed to store direct-mail link tickets; sending links untracked")
		} else {
			body = wrapped
		}
	}

	return body, true
}

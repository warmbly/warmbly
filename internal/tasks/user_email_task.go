package tasks

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
	"github.com/warmbly/warmbly/internal/pkg/mailhtml"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/tasks/proto"
)

func (s *tasksService) HandleUserEmailTask(task *proto.ProcessTask) *errx.Error {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	// STEP 1: Parse task ID
	taskID, err := uuid.Parse(task.TaskId)
	if err != nil {
		errs.CaptureException(err)
		return errx.New(errx.BadRequest, "invalid task ID")
	}

	executionKey := "user-email:" + taskID.String()
	executionStatus := "failed"
	if s.advanced != nil {
		duplicate, xerr := s.advanced.StartTaskExecution(ctx, taskID, executionKey, map[string]interface{}{
			"task_type": "user_email",
		})
		if xerr != nil {
			return xerr
		}
		if duplicate {
			return nil
		}
		defer func() {
			_ = s.advanced.CompleteTaskExecution(ctx, taskID, executionKey, executionStatus, map[string]interface{}{
				"task_type": "user_email",
			})
		}()
	}

	// STEP 2: Load task record
	taskRecord, err := s.taskRepo.GetTask(ctx, taskID)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}

	if taskRecord == nil {
		// A queued Cloud Task is firing for a task row that no longer
		// exists in the DB. Treat as success so Cloud Tasks doesn't
		// retry — the only way this happens is if the row was
		// explicitly removed (e.g. account/org wipe) and we don't
		// want phantom retries piling up.
		log.Info().Str("task_id", taskID.String()).
			Msg("user_email skipped: task row missing (returning success)")
		return nil
	}

	// Soft-cancel path. The dashboard "Scheduled" view cancels a
	// queued send by flipping status to 'cancelled' (no Cloud Tasks
	// DeleteTask call — that's a paid API per cancel). When the
	// queued task fires, we see the non-pending status and return
	// success so Cloud Tasks doesn't retry. Also catches:
	//   - completed (duplicate fire / replay)
	//   - failed / dead_lettered (already terminal)
	//   - active (mid-flight by another worker)
	if taskRecord.Status != "pending" {
		log.Info().
			Str("task_id", taskID.String()).
			Str("status", taskRecord.Status).
			Msg("user_email skipped: task not in pending state")
		return nil
	}

	// STEP 3: Load email_task record (with new columns)
	emailTask, err := s.taskRepo.GetEmailTask(ctx, taskID)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}

	if emailTask == nil {
		return errx.ErrNotFound
	}

	// STEP 4: Load email account
	account, xerr := s.emailRepo.GetByID(ctx, taskRecord.EmailAccountID)
	if xerr != nil {
		return xerr
	}

	// Pre-execution guards. The user may have queued this send
	// hours/days/weeks ago — re-validate that:
	//   (a) the mailbox is still active (not revoked/inactive/deleted)
	//   (b) the org still has unibox/send access (sub didn't lapse)
	// If either fails we cancel the task with a clear reason instead
	// of dispatching to the worker and producing an SMTP failure
	// downstream.
	if account.Status != "active" {
		_ = s.taskRepo.RecordTaskFailure(ctx, taskID,
			"Mailbox no longer active",
			"email account status="+string(account.Status)+" at execution time")
		_ = s.taskRepo.UpdateTaskStatus(ctx, taskID, "cancelled")
		log.Info().Str("task_id", taskID.String()).Str("status", string(account.Status)).
			Msg("user_email cancelled: mailbox not active")
		s.notifyUserEmailFailed(ctx, taskID, account, "Email was not sent",
			fmt.Sprintf("%s did not send your email: the mailbox is not active. Reconnect it and send again.", account.Email))
		return nil
	}
	// Tenancy gate: the entitlement check below is org-scoped, so a mailbox with
	// no workspace would send without it. Fail closed.
	if account.OrganizationID == nil {
		errs.CaptureException(fmt.Errorf("email account %s reached a unibox send with no organization", account.ID))
		_ = s.taskRepo.RecordTaskFailure(ctx, taskID,
			"Mailbox has no workspace",
			"email account organization_id is NULL at execution time")
		_ = s.taskRepo.UpdateTaskStatus(ctx, taskID, "cancelled")
		log.Error().Str("task_id", taskID.String()).Str("email_account_id", account.ID.String()).
			Msg("user_email cancelled: mailbox has no organization")
		return nil
	}
	if s.featureGate != nil {
		canUse, _ := s.featureGate.CanUseUnibox(ctx, *account.OrganizationID)
		if !canUse {
			_ = s.taskRepo.RecordTaskFailure(ctx, taskID,
				"Subscription does not allow sending",
				"feature gate CanUseUnibox=false at execution time")
			_ = s.taskRepo.UpdateTaskStatus(ctx, taskID, "cancelled")
			log.Info().Str("task_id", taskID.String()).
				Msg("user_email cancelled: feature gate denied at execution time")
			s.notifyUserEmailFailed(ctx, taskID, account, "Email was not sent",
				fmt.Sprintf("%s did not send your email: the workspace's plan does not include sending from the unibox.", account.Email))
			return nil
		}
	}

	// Checked while the task is still pending, so a failed read retries it.
	admissionErr := s.sendAdmission(ctx, account)
	if admissionErr != nil && !errors.Is(admissionErr, repository.ErrSendAdmissionDenied) {
		errs.CaptureException(admissionErr)
		return errx.InternalError()
	}
	planAllowance := 0
	if admissionErr == nil {
		if planAllowance, xerr = s.manualPlanAllowance(ctx, *account.OrganizationID); xerr != nil {
			return xerr
		}
	}
	// Read while pending too, so a failed read retries; files that are gone
	// refuse the send rather than letting it leave without them.
	attachmentRefs, aerr := s.uniboxAttachmentRefs(ctx, *account.OrganizationID, emailTask.AttachmentIDs)
	if aerr != nil && !errors.Is(aerr, ErrUniboxAttachmentsMissing) {
		errs.CaptureException(aerr)
		return errx.InternalError()
	}
	if admissionErr == nil && aerr != nil {
		admissionErr = aerr
	}

	// STEP 5: Claim from pending only, so a cancel that committed first ends the send here.
	claimed, err := s.taskRepo.ClaimPendingTask(ctx, taskID)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}
	if !claimed {
		log.Info().Str("task_id", taskID.String()).Msg("user_email skipped: task left pending before it was claimed")
		return nil
	}
	if admissionErr != nil {
		if xerr := s.refuseUserEmail(ctx, taskID, account, admissionErr); xerr != nil {
			return xerr
		}
		// Only once the refusal is recorded, so a retried task never runs
		// alongside a reopened draft that could be approved a second time.
		if errors.Is(aerr, ErrUniboxAttachmentsMissing) {
			s.reopenApprovedDraft(ctx, *account.OrganizationID, emailTask.AIDraftID, taskID)
		}
		return nil
	}

	// STEP 6: Add signature if SignatureSync, then any forwarded message under it
	signed := *account
	signed.SignatureHTML = s.trackedSignature(ctx, taskID, emailTask, account)
	bodyHTML, bodyPlain := userEmailBodies(emailTask, &signed)

	// STEP 7: Generate Message-ID, on the domain the message is From.
	messageID := generateMessageID(account.SendFrom())

	// STEP 8: Build InReplyTo string
	var inReplyTo string
	if len(emailTask.InReplyTo) > 0 && mailhdr.ValidMessageID(emailTask.InReplyTo[0]) {
		inReplyTo = emailTask.InReplyTo[0]
	}

	// The composer's thread is persisted on the task row; without carrying it
	// through, every dashboard reply starts a new conversation.
	var threadID string
	if emailTask.ThreadID != nil {
		threadID = *emailTask.ThreadID
	}
	// The row names the conversation; only Gmail has a provider handle, and a
	// mailbox may only use its own. Without one the reply threads on In-Reply-To.
	if threadID != "" && account.Provider != string(models.InboxProviderGoogle) {
		threadID = ""
	} else if threadID != "" {
		handle, herr := s.taskRepo.ProviderThreadForMailbox(ctx, account.ID, threadID)
		if herr != nil {
			// Gmail refusing a handle it does not know is retried without one.
			log.Warn().Err(herr).Str("task_id", taskID.String()).Msg("user_email: could not resolve the mailbox's own thread; keeping the conversation's")
		} else {
			threadID = handle
		}
	}

	// STEP 9: Build EmailMessage and send via worker
	emailMsg := EmailMessage{
		From:      account.Email,
		To:        emailTask.To,
		CC:        emailTask.CC,
		BCC:       emailTask.BCC,
		Subject:   emailTask.Subject,
		BodyHTML:  bodyHTML,
		BodyPlain: bodyPlain,
		InReplyTo: inReplyTo,
		MessageID: messageID,
		ThreadID:  threadID,
		IsWarmup:  false,
		Tracking:  nil,

		Attachments: attachmentRefs,

		ManualPlanAllowance: planAllowance,
	}

	if err := s.emailSender.Send(ctx, taskID, emailMsg, *account); err != nil {
		if !errors.Is(err, ErrSendDispatchUnknown) {
			return s.refuseUserEmail(ctx, taskID, account, err)
		}
		// The command may be with a worker, so the task is kept for evidence
		// rather than retried, and the owner is told it may not have left.
		_ = s.taskRepo.RecordTaskFailure(ctx, taskID, "Send outcome unknown", err.Error())
		if s.advanced != nil {
			_ = s.advanced.CaptureTaskDeadLetter(ctx, taskID, "user_email", map[string]interface{}{
				"account_id": account.ID.String(),
				"to":         emailTask.To,
			}, err.Error(), 1)
			_ = s.taskRepo.UpdateTaskStatus(ctx, taskID, "dead_lettered")
		}
		s.notifyUserEmailFailed(ctx, taskID, account, "Email may not have been sent",
			fmt.Sprintf("%s could not confirm your email was handed to its sending worker. Check Sent before sending it again.", account.Email))
		return nil
	}

	// STEP 10: Update task record
	taskRecord.MessageID = messageID
	taskRecord.Status = "completed"

	// STEP 11: Mark task completed (with advisory lock)
	if err := s.taskRepo.UpdateTaskStatusWithLock(ctx, taskID, "completed"); err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}

	// STEP 12: Publish events
	log.Info().Str("task_id", task.TaskId).Str("account_id", account.ID.String()).Msg("user email sent")

	executionStatus = "completed"
	return nil
}

// trackedSignature is the mailbox's HTML signature with its links wrapped when
// the note was tracked at queue time, so signature clicks count like the note's.
// Any failure leaves the signature as written.
func (s *tasksService) trackedSignature(ctx context.Context, taskID uuid.UUID, emailTask *repository.EmailTask, account *models.Email) string {
	signature := account.SignatureHTML
	if !emailTask.Tracked || !account.SignatureSync || signature == "" || s.trackedLinkRepo == nil {
		return signature
	}
	host := MailboxTrackingHost(account)
	if host == "" {
		return signature
	}
	wrapped, links := TrackLinks(signature, LinkTracking{TaskID: taskID, TrackingDomain: host, Wrap: true})
	if len(links) == 0 {
		return signature
	}
	if err := s.trackedLinkRepo.CreateBatch(ctx, links); err != nil {
		log.Warn().Err(err).Str("task_id", taskID.String()).Msg("failed to store signature link tickets; sending the signature untracked")
		return signature
	}
	return wrapped
}

// userEmailBodies assembles what a unibox send puts on the wire: the body, the
// mailbox signature when it syncs, then the message a forward carries.
func userEmailBodies(emailTask *repository.EmailTask, account *models.Email) (bodyHTML, bodyPlain string) {
	bodyHTML = emailTask.BodyHTML
	bodyPlain = emailTask.BodyPlain
	forwarding := emailTask.ForwardedHTML != "" || emailTask.ForwardedPlain != ""

	if account.SignatureSync {
		// A forward is signed even with no note, above the message it carries.
		if bodyHTML != "" || forwarding {
			bodyHTML = AddSignature(bodyHTML, account.SignatureHTML, true)
		}
		if bodyPlain != "" {
			bodyPlain = AddSignature(bodyPlain, account.SignaturePlain, false)
		} else if forwarding {
			bodyPlain = strings.TrimLeft(AddSignature("", account.SignaturePlain, false), "\n")
		}
	}
	bodyHTML, bodyPlain = AppendForwarded(bodyHTML, bodyPlain, emailTask.ForwardedHTML, emailTask.ForwardedPlain)

	// Signature included, so a stylesheet in either half lands on the elements
	// it matches. A no-op for a body with no <style>.
	return mailhtml.InlineCSS(bodyHTML), bodyPlain
}

// refuseUserEmail ends a unibox send that provably never left: the failure is
// recorded with its admission code and the mailbox owner is told why. Nothing
// was reserved, so a refusal that cannot be recorded goes back to pending and
// the delivery is retried rather than acknowledged.
func (s *tasksService) refuseUserEmail(ctx context.Context, taskID uuid.UUID, account *models.Email, err error) *errx.Error {
	detail := err.Error()
	if code := repository.SendAdmissionCode(err); code != "" {
		detail = code + ": " + detail
	}
	if rerr := s.taskRepo.RecordTaskFailure(ctx, taskID, "Send refused", detail); rerr != nil {
		errs.CaptureException(fmt.Errorf("record unibox send refusal: %w", rerr))
		if perr := s.taskRepo.UpdateTaskStatus(ctx, taskID, "pending"); perr != nil {
			errs.CaptureException(fmt.Errorf("return refused unibox send to pending: %w", perr))
		}
		return errx.InternalError()
	}
	log.Info().Str("task_id", taskID.String()).Str("account_id", account.ID.String()).Err(err).
		Msg("user_email refused before dispatch")
	s.notifyUserEmailFailed(ctx, taskID, account, "Email was not sent",
		fmt.Sprintf("%s did not send your email: %s", account.Email, userEmailRefusalReason(err)))
	return nil
}

// userEmailRefusalReason says why a unibox send was refused, in words the
// sender can act on.
func userEmailRefusalReason(err error) string {
	var limit *repository.ManualSendLimitError
	var suppressed *repository.RecipientSuppressedError
	switch {
	case errors.As(err, &suppressed):
		return fmt.Sprintf("%s is on your suppression list. Remove the entry under Contacts > Suppression list to email it.", suppressed.Address)
	case errors.Is(err, repository.ErrRecipientSuppressed):
		return "a recipient is on your suppression list. Remove the entry under Contacts > Suppression list to email it."
	case errors.As(err, &limit):
		return models.ManualSendRefusal(limit.Window, limit.Limit)
	case errors.Is(err, repository.ErrManualSendLimit):
		return "the mailbox has reached its fair-use limit for unibox sends. Try again later or send from another mailbox."
	case errors.Is(err, ErrUniboxAttachmentsMissing):
		return "a file attached to it is no longer available. Attach it again and send."
	case errors.Is(err, ErrWorkerOffline), errors.Is(err, ErrWorkerUnconfirmed):
		return "its sending worker is offline. Try again in a few minutes."
	case errors.Is(err, repository.ErrSendAdmissionDenied):
		return "the mailbox cannot send right now. It may be paused or reconnecting, held after a send problem, or cooling down after a provider limit."
	default:
		return "the send could not be prepared. Try again."
	}
}

// manualPlanAllowance is the workspace's plan-based unibox allowance, read
// while the task is still pending so a failed read retries it. No gate (or a
// plan without a daily limit, or a self-hosted instance) means no plan bound.
func (s *tasksService) manualPlanAllowance(ctx context.Context, org uuid.UUID) (int, *errx.Error) {
	if s.featureGate == nil {
		return 0, nil
	}
	daily, xerr := s.featureGate.GetDailyEmailLimit(ctx, org)
	if xerr != nil {
		return 0, xerr
	}
	return models.ManualSendWorkspaceAllowance(daily), nil
}

// reopenApprovedDraft returns the agent draft an approval queued this send from
// to pending review, so its files can be replaced or the draft discarded. It is
// best effort: a draft already resolved another way, or a newer pending draft on
// the thread (one pending draft per thread), leaves it approved, as before.
func (s *tasksService) reopenApprovedDraft(ctx context.Context, orgID uuid.UUID, draftID *uuid.UUID, taskID uuid.UUID) {
	if s.agentDrafts == nil || draftID == nil {
		return
	}
	reopened, err := s.agentDrafts.RevertApprovedToPending(ctx, orgID, *draftID)
	if err != nil {
		log.Warn().Err(err).Str("task_id", taskID.String()).Str("draft_id", draftID.String()).
			Msg("user_email: could not return the approved draft to review after a missing file")
		return
	}
	log.Info().Str("task_id", taskID.String()).Str("draft_id", draftID.String()).Bool("reopened", reopened).
		Msg("user_email: send refused for a missing file; returning the approved draft to review")
}

// ErrUniboxAttachmentsMissing refuses a unibox send whose named files are gone
// or no longer the organization's.
var ErrUniboxAttachmentsMissing = errors.New("unibox send names attachments that are no longer available")

// uniboxAttachmentRefs resolves a unibox send's files, within the mailbox's
// organization, to the refs the worker fetches from object storage.
func (s *tasksService) uniboxAttachmentRefs(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) ([]models.AttachmentRef, error) {
	if len(ids) == 0 {
		return nil, nil
	}
	if s.uniboxAttachments == nil {
		return nil, ErrUniboxAttachmentsMissing
	}
	atts, err := s.uniboxAttachments.ListByIDs(ctx, orgID, ids)
	if err != nil {
		return nil, err
	}
	if len(atts) != len(ids) {
		return nil, ErrUniboxAttachmentsMissing
	}
	refs := make([]models.AttachmentRef, 0, len(atts))
	for _, a := range atts {
		refs = append(refs, a.Ref())
	}
	return refs, nil
}

func (s *tasksService) notifyUserEmailFailed(ctx context.Context, taskID uuid.UUID, account *models.Email, title, message string) {
	if s.streamingPublisher == nil {
		return
	}
	s.streamingPublisher.PublishEmailError(ctx, account.UserID, account.ID, taskID, title, message)
}

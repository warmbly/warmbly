package worker

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/app/worker/wmail"
	"github.com/warmbly/warmbly/internal/client/smtpimap/smtp"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/emsg"
	"github.com/warmbly/warmbly/internal/repository"
)

// errMailboxNotLoaded is what an owner reads when the worker never connected the mailbox.
const errMailboxNotLoaded = models.MailboxNotLoadedPrefix + ", so nothing was sent. Active mailboxes are reloaded automatically."

func (w *WorkerService) HandleSendEmail(ctx context.Context, sendEmail models.SendEmail) error {
	pending, hasPending := w.pendingSendResults.Load(sendEmail.TaskID)
	workerID, workerIDErr := uuid.Parse(w.ID)
	var dispatch repository.WorkerWarmupDispatch
	var requiresNonce bool
	var sealedBody []byte
	postgres := emsg.IsDispatchKey(sendEmail.BodyS3Key)
	{
		if d, ok := w.SyncContextRepository.(repository.WorkerWarmupDispatch); ok {
			if workerIDErr != nil || workerID == uuid.Nil {
				return errors.New("invalid warmup worker identity")
			}
			dispatch = d
			var state *repository.WarmupDispatchState
			var err error
			if postgres && !hasPending {
				reader, ok := d.(repository.WorkerBodyDispatch)
				if !ok {
					return errors.New("dispatch body authority unavailable")
				}
				state, err = reader.InspectBodyDispatch(ctx, sendEmail.TaskID, sendEmail.EmailID, workerID)
			} else {
				state, err = d.WarmupDispatch(ctx, sendEmail.TaskID, sendEmail.EmailID, workerID, uuid.Nil, false, nil)
			}
			if err != nil {
				return err
			}
			if state == nil {
				return errors.New("warmup dispatch authority unavailable")
			}
			requiresNonce = state.State == "authorized"
			sealedBody = state.Body
			if requiresNonce && (postgres || state.Recipients != nil) {
				recipients := append(append(append([]string{}, sendEmail.To...), sendEmail.Cc...), sendEmail.Bcc...)
				if state.OrganizationID == nil || *state.OrganizationID != sendEmail.OrgID || !repository.MatchOutboundRecipients(state.Recipients, recipients) {
					return errors.New("send envelope does not match durable authorization")
				}
			}
			if hasPending {
				return w.replayPendingSend(ctx, sendEmail, workerID, pending.(pendingSendResult))
			}
			if state.State == "denied" {
				return nil
			}
			if sendEmail.IsWarmup && state.State == "legacy" {
				return nil
			}
			if state.State == "started" {
				return nil
			}
			if state.State == "finished" {
				return w.replayWarmupResult(state.Result)
			}
			if !requiresNonce && state.State != "legacy" {
				return errors.New("invalid warmup dispatch state")
			}
		}
	}
	if hasPending {
		return w.replayPendingSend(ctx, sendEmail, workerID, pending.(pendingSendResult))
	}
	if postgres && (!requiresNonce || len(sealedBody) == 0) {
		return errors.New("authorized dispatch body unavailable")
	}
	if postgres && emsg.DispatchKey(sealedBody) != sendEmail.BodyS3Key {
		// A command for an earlier reservation cannot consume the current one.
		return nil
	}
	if sendEmail.IsWarmup && dispatch == nil {
		return errors.New("warmup dispatch authority unavailable")
	}
	log.Info().
		Str("task_id", sendEmail.TaskID.String()).
		Str("email_id", sendEmail.EmailID.String()).
		Bool("is_warmup", sendEmail.IsWarmup).
		Msg("Processing send email event")

	// Get the email account from MailManager
	mail, exists := w.loadedMailbox(ctx, sendEmail.EmailID)

	if !exists {
		// Redelivery cannot approve a changed certificate. The mailbox stays disconnected until confirmed.
		if refusal, ok := w.loadTLSFailures.Load(sendEmail.EmailID); ok {
			mailErr := refusal.(*errx.MailError)
			return w.sendEmailFailure(sendEmail.TaskID, mailErr.Code, mailErr.Message)
		}
		if w.OnMailboxMissing != nil {
			w.OnMailboxMissing(sendEmail.EmailID)
		}
		// The mailbox is not loaded here: it is still being added (its
		// ADD_EMAIL is queued behind this send), or this worker restarted and
		// the reconciler has not re-shipped it yet. Leave the send for
		// redelivery a few times so a queued ADD_EMAIL gets processed first,
		// then report the failure so the control plane retries the step.
		return w.failSend(ctx, sendEmail, errMailboxNotLoaded, true)
	}

	if sendEmail.OrgID != uuid.Nil && (mail.OrgID == nil || *mail.OrgID != sendEmail.OrgID) {
		return errors.New("send organization does not own loaded mailbox")
	}
	transportGeneration := mail.TransportGeneration

	subject, err := w.openSendField(ctx, sendEmail.OrgID, sendEmail.Subject)
	if err != nil {
		return w.failUnopenedSend(ctx, sendEmail, err)
	}

	var body *sendBody
	if postgres {
		body, err = w.openDispatchBody(ctx, sendEmail, workerID, sealedBody)
	} else {
		body, err = w.fetchEmailBody(ctx, sendEmail.OrgID, sendEmail.BodyS3Key)
	}
	if errors.Is(err, errSendKeyUnavailable) || errors.Is(err, errSendUndecryptable) {
		return w.failUnopenedSend(ctx, sendEmail, err)
	}
	if err != nil {
		log.Error().Err(err).Str("task_id", sendEmail.TaskID.String()).Msg("Failed to read dispatch body")
		return w.failSend(ctx, sendEmail, fmt.Sprintf("failed to fetch email body: %v", err), true)
	}

	// Fetch each attachment's bytes from object storage by key. A fetch failure
	// fails the send rather than silently dropping a file the user expects.
	attachments, err := w.fetchAttachments(ctx, body.Attachments)
	if err != nil {
		log.Error().Err(err).Str("task_id", sendEmail.TaskID.String()).Msg("Failed to fetch attachment bytes from S3")
		return w.failSend(ctx, sendEmail, fmt.Sprintf("failed to fetch attachment: %v", err), true)
	}

	// Use unified Send method
	if requiresNonce && body.DispatchNonce == "" {
		return errors.New("warmup dispatch nonce missing")
	}
	if body.DispatchNonce != "" {
		if dispatch == nil {
			return errors.New("warmup dispatch authority unavailable")
		}
		nonce, err := uuid.Parse(body.DispatchNonce)
		if err != nil {
			return err
		}
		state, err := dispatch.WarmupDispatch(ctx, sendEmail.TaskID, sendEmail.EmailID, workerID, nonce, true, nil)
		if err != nil {
			return err
		}
		if state.State == "finished" {
			return w.replayWarmupResult(state.Result)
		}
		if state.State != "execute" {
			return nil
		}
	}
	w.recordSendAttempt()
	sendStart := time.Now()
	result := mail.Send(ctx, &wmail.SendRequest{
		TaskID:         sendEmail.TaskID,
		To:             sendEmail.To,
		Cc:             sendEmail.Cc,
		Bcc:            sendEmail.Bcc,
		MessageID:      sendEmail.MessageID,
		Subject:        subject,
		BodyPlain:      body.Plain,
		BodyHTML:       body.HTML,
		InReplyTo:      sendEmail.InReplyTo,
		References:     body.References,
		Parent:         sendEmail.Parent,
		IsWarmup:       sendEmail.IsWarmup,
		WarmupToken:    sendEmail.WarmupToken,
		UnsubscribeURL: sendEmail.UnsubscribeURL,
		Attachments:    attachments,
		FromName:       body.FromName,
		FromEmail:      body.FromEmail,
		ReplyTo:        body.ReplyTo,
	})
	w.recordSendLatency(time.Since(sendStart))
	w.recordSendOutcome(result)
	stored := models.SendEmailResult{TransportGeneration: transportGeneration, TaskID: sendEmail.TaskID, Success: result.Success, MessageID: result.MessageID, ProviderMsgID: result.ProviderMsgID, ThreadID: result.ThreadID, SentAt: time.Now().UTC()}
	if result.Error != nil {
		stored.Error = wmail.MailErrorToSendError(result.Error)
		stored.LegacyErrorMsg = result.Error.Message
	}
	p := pendingSendResult{result: stored, mailboxID: sendEmail.EmailID, orgID: sendEmail.OrgID, workerID: workerID,
		nonce: body.DispatchNonce, bodyKey: sendEmail.BodyS3Key, recipients: append(append(append([]string{}, sendEmail.To...), sendEmail.Cc...), sendEmail.Bcc...)}
	if body.DispatchNonce != "" {
		p.dispatch = dispatch
	}
	w.pendingSendResults.Store(sendEmail.TaskID, p)
	if err := w.reportSendResult(ctx, p); err != nil {
		return err
	}

	if result.Success {
		log.Info().
			Str("task_id", sendEmail.TaskID.String()).
			Str("message_id", result.MessageID).
			Str("provider_msg_id", result.ProviderMsgID).
			Str("thread_id", result.ThreadID).
			Msg("Email sent successfully")

		if !postgres {
			w.deleteTransportEmailBody(ctx, sendEmail.TaskID, sendEmail.BodyS3Key)
		}

	} else {
		log.Error().
			Str("task_id", sendEmail.TaskID.String()).
			Msg("Email send failed")

		if result.Error != nil {
			w.sendMailboxError(sendEmail.TaskID, sendEmail.EmailID, mail, result.Error)
		}
	}

	return nil
}

func (w *WorkerService) replayWarmupResult(result *models.SendEmailResult) error {
	if result == nil {
		return errors.New("warmup result unavailable")
	}
	return w.reportSendResult(context.Background(), pendingSendResult{result: *result})
}

func (w *WorkerService) deleteTransportEmailBody(ctx context.Context, taskID uuid.UUID, s3Key string) {
	if w.Storage == nil || s3Key == "" {
		return
	}

	if err := w.Storage.Delete(ctx, s3Key); err != nil {
		log.Warn().
			Err(err).
			Str("task_id", taskID.String()).
			Str("s3_key", s3Key).
			Msg("Failed to delete transport email body from S3")
	}
}

// sendBody is what one send needs out of the transport blob: the decrypted
// bodies, the attachment refs, and the sender identity resolved at publish
// time. The identity fields are empty when the publisher predates them, which
// means "use the mailbox's own".
type sendBody struct {
	DispatchNonce string
	References    string
	Plain         string
	HTML          string
	Attachments   []emsg.Attachment
	FromName      string
	FromEmail     string
	ReplyTo       string
}

func (w *WorkerService) openDispatchBody(ctx context.Context, command models.SendEmail, worker uuid.UUID, sealed []byte) (*sendBody, error) {
	if w.CipherService == nil {
		return nil, errSendKeyUnavailable
	}
	key, err := w.CipherService.Cipher(ctx, command.OrgID)
	if err != nil {
		return nil, errSendKeyUnavailable
	}
	data, err := key.OpenBytes(sealed, emsg.DispatchScope(command.TaskID, command.EmailID, worker))
	if err != nil {
		return nil, errSendUndecryptable
	}
	blob, err := emsg.DecodeBinary(bytes.NewReader(data))
	if err != nil {
		return nil, errSendUndecryptable
	}
	return decodedSendBody(blob, string(blob.PlainText), string(blob.HTMLBody)), nil
}

// fetchEmailBody reads legacy objects with individually sealed text parts.
func (w *WorkerService) fetchEmailBody(ctx context.Context, orgID uuid.UUID, s3Key string) (*sendBody, error) {
	if w.Storage == nil {
		return nil, fmt.Errorf("storage client not configured")
	}

	// Get object from storage
	body, err := w.Storage.Get(ctx, s3Key)
	if err != nil {
		return nil, fmt.Errorf("failed to get S3 object: %w", err)
	}
	defer body.Close()

	// Read the body
	data, err := io.ReadAll(body)
	if err != nil {
		return nil, fmt.Errorf("failed to read S3 object: %w", err)
	}

	// Decode using emsg
	blob, err := emsg.DecodeBinary(bytes.NewReader(data))
	if err != nil {
		return nil, fmt.Errorf("failed to decode emsg blob: %w", err)
	}

	bodyPlain := string(blob.PlainText)
	bodyHTML := string(blob.HTMLBody)

	if bodyPlain, err = w.openSendField(ctx, orgID, bodyPlain); err != nil {
		return nil, err
	}
	if bodyHTML, err = w.openSendField(ctx, orgID, bodyHTML); err != nil {
		return nil, err
	}

	return decodedSendBody(blob, bodyPlain, bodyHTML), nil
}

func decodedSendBody(blob *emsg.EmailBlob, bodyPlain, bodyHTML string) *sendBody {
	return &sendBody{
		Plain:         bodyPlain,
		HTML:          bodyHTML,
		Attachments:   blob.Attachments,
		FromName:      blob.FromName,
		FromEmail:     blob.FromEmail,
		ReplyTo:       blob.ReplyTo,
		References:    blob.References,
		DispatchNonce: blob.DispatchNonce,
	}
}

// fetchAttachments downloads each attachment's bytes from object storage by
// key, returning wmail attachments ready to be MIME-encoded. The bytes are
// stored as-is (not user-encrypted), so no cipher pass is needed here.
func (w *WorkerService) fetchAttachments(ctx context.Context, refs []emsg.Attachment) ([]wmail.Attachment, error) {
	if len(refs) == 0 {
		return nil, nil
	}
	if w.Storage == nil {
		return nil, fmt.Errorf("storage client not configured")
	}

	out := make([]wmail.Attachment, 0, len(refs))
	for _, ref := range refs {
		rc, err := w.Storage.Get(ctx, ref.S3Key)
		if err != nil {
			return nil, fmt.Errorf("get attachment %s: %w", ref.Filename, err)
		}
		data, readErr := io.ReadAll(rc)
		rc.Close()
		if readErr != nil {
			return nil, fmt.Errorf("read attachment %s: %w", ref.Filename, readErr)
		}

		mimeType := ref.MimeType
		if mimeType == "" {
			mimeType = "application/octet-stream"
		}
		out = append(out, wmail.Attachment{
			Filename: ref.Filename,
			MimeType: mimeType,
			Data:     data,
		})
	}
	return out, nil
}

// sendEmailSuccess sends a success result back to the jobs service. threadID is
// the provider conversation handle (Gmail only, empty elsewhere) the control
// plane needs to append the next step of a sequence to the same thread.
func (w *WorkerService) sendEmailSuccess(taskID uuid.UUID, messageID, providerMsgID, threadID string) {
	result := models.SendEmailResult{
		TaskID:        taskID,
		Success:       true,
		MessageID:     messageID,
		ProviderMsgID: providerMsgID,
		ThreadID:      threadID,
		SentAt:        time.Now(),
	}

	if err := w.Produce(models.JobEventTypeEmailSent, taskID.String(), result); err != nil {
		log.Error().Err(err).Str("task_id", taskID.String()).Msg("Failed to produce email sent event")
	}
}

// Report unattempted sends before either broker's retry budget expires.
const sendNotLoadedRedeliveries = 5

// failSend reports a send the worker could not attempt. A retryable condition
// is first left for bus redelivery (returning an error naks the message) so a
// queued ADD_EMAIL or a storage blip can clear; once the redeliveries are
// spent, when the bus does not redeliver, or when the condition is not
// retryable, the failure result is produced and the message is acked, handing
// the retry to the control plane.
func (w *WorkerService) failSend(ctx context.Context, sendEmail models.SendEmail, reason string, retryable bool) error {
	if d := deliveryOf(ctx); retryable && d.redelivers && d.attempt < sendNotLoadedRedeliveries {
		return errors.New(reason)
	}
	return w.sendEmailFailure(sendEmail.TaskID, errx.MailErrorCodeServerUnreachable, reason)
}

// Fixed reasons for a send the worker could not open; they never carry the underlying error.
const (
	sendReasonKeyUnavailable = "Nothing was sent because Warmbly could not load this workspace's encryption key just now. This is a problem on Warmbly's side, not with the mailbox or the recipient. A campaign tries the step again on its own; send a single email again in a few minutes. If it keeps happening, contact Warmbly support, or your instance's operator if Warmbly is self-hosted."
	sendReasonUndecryptable  = "Nothing was sent because Warmbly could not read the stored message. This is a problem on Warmbly's side, not with the mailbox or the recipient. Contact Warmbly support, or your instance's operator if Warmbly is self-hosted, and mention when it failed."
)

var (
	errSendKeyUnavailable = errors.New("send: workspace key unavailable")
	errSendUndecryptable  = errors.New("send: message could not be decrypted")
)

// openSendField decrypts one sealed send field; an empty field stays empty.
func (w *WorkerService) openSendField(ctx context.Context, orgID uuid.UUID, sealed string) (string, error) {
	if w.CipherService == nil || sealed == "" {
		return sealed, nil
	}
	c, err := w.CipherService.Cipher(ctx, orgID)
	if err != nil {
		return "", errSendKeyUnavailable
	}
	plain, err := c.Decrypt(ctx, sealed)
	if err != nil {
		return "", errSendUndecryptable
	}
	return plain, nil
}

// failUnopenedSend answers a send it could not open; a missing key is retried, unreadable ciphertext is not.
func (w *WorkerService) failUnopenedSend(ctx context.Context, sendEmail models.SendEmail, err error) error {
	log.Error().Str("task_id", sendEmail.TaskID.String()).Str("class", err.Error()).Msg("Send not opened")
	if errors.Is(err, errSendKeyUnavailable) {
		return w.failSend(ctx, sendEmail, sendReasonKeyUnavailable, true)
	}
	return w.failSend(ctx, sendEmail, sendReasonUndecryptable, false)
}

// Account-level refusals additionally raise their typed mailbox event.
func (w *WorkerService) sendMailboxError(taskID uuid.UUID, emailID uuid.UUID, mail *wmail.WMail, mailErr *errx.MailError) {
	// A send held on the worker never reached the server, so it says nothing about the mailbox.
	if mailErr.Failure != nil && mailErr.Failure.Protocol == "smtp" && mailErr.Failure.Stage == smtp.PaceStage {
		return
	}
	// Determine the appropriate event type based on error
	eventType := wmail.DetermineErrorEventType(mailErr)

	// Account-level conditions also raise their typed event with full context
	if eventType == models.JobEventTypeEmailAuthError ||
		eventType == models.JobEventTypeEmailDisabled ||
		eventType == models.JobEventTypeEmailRateLimited ||
		eventType == models.JobEventTypeEmailServerError {

		userInfo := mailErr.GetUserErrorInfo()
		errorEvent := models.EmailErrorEvent{
			TransportGeneration: mail.TransportGeneration,
			Operation:           models.MailTransportSend,
			TaskID:              taskID.String(),
			EmailAccountID:      emailID.String(),
			UserID:              mail.UserID.String(),
			ErrorCode:           string(mailErr.Code),
			ErrorType:           string(mailErr.Type),
			ResolveMethod:       string(mailErr.ResolveMethod),
			Message:             mailErr.Message,
			UserVisible:         mailErr.IsUserVisible(),
			UserTitle:           userInfo.Title,
			UserMessage:         userInfo.Message,
			ActionRequired:      userInfo.ActionRequired,
			Timestamp:           wmail.ErrorObservedTimestamp(mailErr),
		}

		if err := w.Produce(eventType, emailID.String(), errorEvent); err != nil {
			log.Error().Err(err).Str("email_id", emailID.String()).Msg("Failed to produce email error event")
		}
	}
}

// sendEmailFailure reports a retryable mailbox failure before dispatch.
func (w *WorkerService) sendEmailFailure(taskID uuid.UUID, code errx.MailErrorCode, errorMsg string) error {
	now := time.Now().UTC()
	result := models.SendEmailResult{
		TaskID:         taskID,
		Success:        false,
		LegacyErrorMsg: errorMsg,
		SentAt:         now,
		Error: &models.EmailSendError{Code: string(code), Message: errorMsg, Failure: &errx.SendFailure{
			Protocol: "internal", Stage: "prepare", Disposition: errx.SendRetry, Scope: "mailbox", ObservedAt: now,
		}},
	}

	if err := w.Produce(models.JobEventTypeEmailFailed, taskID.String(), result); err != nil {
		log.Error().Err(err).Str("task_id", taskID.String()).Msg("Failed to produce email failure event")
		return err
	}
	return nil
}

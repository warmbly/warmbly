package tasks

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/redis/go-redis/v9"
	"github.com/warmbly/warmbly/internal/events"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

// EmailMessage represents an email to be sent
type EmailMessage struct {
	From          string
	To            []string
	CC            []string
	BCC           []string
	Subject       string
	BodyHTML      string
	BodyPlain     string
	InReplyTo     string
	References    []string
	DispatchNonce string
	MessageID     string
	// ThreadID is the provider-side conversation handle. Gmail only appends to
	// an existing thread when it is set on the outbound message; a matching
	// Subject and In-Reply-To are not enough.
	ThreadID       string
	IsWarmup       bool
	Tracking       *models.TrackingInfo
	WarmupToken    string
	UnsubscribeURL string
	// Only references travel in the body payload. Attachment bytes stay in object storage.
	Attachments []models.AttachmentRef
	// ManualPlanAllowance is the workspace's plan-based unibox recipients in
	// 24 hours; 0 means no plan bound.
	ManualPlanAllowance int
}

// EmailSender interface for sending emails via workers
type EmailSender interface {
	Send(ctx context.Context, taskID uuid.UUID, msg EmailMessage, account models.Email) error
}

// WorkerLiveness reports whether a worker is still heartbeating. Satisfied by
// repository.WorkerRepository.
type WorkerLiveness interface {
	IsWorkerLive(ctx context.Context, workerID uuid.UUID) (bool, error)
}

// ErrWorkerOffline is returned by Send when no heartbeating worker holds the
// mailbox: none is assigned, or the one assigned stopped heartbeating. The send
// is not published: a command queued for a worker that is gone is never
// executed and never answered, which would leave the step looking sent
// forever. The worker reconciler places the mailbox on a live worker, and the
// scheduler passes the mailbox over until it has.
var ErrWorkerOffline = errors.New("the mailbox's sending worker is offline")

// ErrWorkerUnconfirmed is returned by Send when the worker's liveness could not
// be read. Nothing is published, and it says nothing about the recipient.
var ErrWorkerUnconfirmed = errors.New("the mailbox's sending worker could not be confirmed live")

// ErrSendDispatchUnknown wraps a failure of the publish call itself. Every
// other Send failure happens before anything is published and is safe to retry
// immediately; this one is not, because the bus may have taken the command and
// a worker may still deliver it. A campaign send that fails this way keeps its
// reservation and is left to the worker result (or the reclaimer) rather than
// being offered again.
var ErrSendDispatchUnknown = errors.New("the send was not confirmed as queued and may already be on its way to a worker")

var ErrWarmupDispatchDeferred = errors.New("the warmup send was not published and has already been rescheduled")

var errDispatchReleased = errors.New("the unpublished dispatch reservation was released")

type emailSender struct {
	emailRepo repository.EmailRepository
	publisher events.Publisher
	liveness  WorkerLiveness
	admission repository.OutboundAdmissionRepository
}

// NewEmailSender creates a new email sender
func NewEmailSender(emailRepo repository.EmailRepository, publisher events.Publisher) EmailSender {
	return &emailSender{
		emailRepo: emailRepo,
		publisher: publisher,
	}
}

// WireWorkerLiveness makes Send refuse to publish to a worker that is not
// heartbeating. Optional; without it Send trusts the assignment.
func (s *emailSender) WireWorkerLiveness(l WorkerLiveness) {
	s.liveness = l
}

func (s *emailSender) WarmupWorkerReady(ctx context.Context, account models.Email) (bool, error) {
	capable, ok := s.liveness.(interface {
		SupportsWarmupSendProtocol(context.Context, uuid.UUID) (bool, error)
	})
	if !ok || account.WorkerID == nil {
		return false, errors.New("warmup worker capability unavailable")
	}
	return capable.SupportsWarmupSendProtocol(ctx, *account.WorkerID)
}

func (s *emailSender) WireSendAdmission(r repository.OutboundAdmissionRepository) { s.admission = r }

// Send publishes an email to the worker service for sending
func (s *emailSender) Send(ctx context.Context, taskID uuid.UUID, msg EmailMessage, account models.Email) error {
	// Get worker ID for this email account
	workerID := account.WorkerID
	if workerID == nil {
		return fmt.Errorf("%w: no worker holds mailbox %s", ErrWorkerOffline, account.Email)
	}
	if s.liveness != nil {
		live, err := s.liveness.IsWorkerLive(ctx, *workerID)
		if err != nil {
			return fmt.Errorf("%w: worker %s: %w", ErrWorkerUnconfirmed, workerID, err)
		}
		if !live {
			return fmt.Errorf("%w (worker %s, mailbox %s)", ErrWorkerOffline, workerID, account.Email)
		}
	}

	// Email content is sealed with the organization DEK; an account without an
	// organization cannot be encrypted for transport.
	if account.OrganizationID == nil {
		return fmt.Errorf("email account %s has no organization", account.ID)
	}

	// Warmup is plain text unless it carries campaign copy, which the task sets.
	bodyHTML := msg.BodyHTML

	// Create send email params
	params := &events.SendEmailParams{
		TaskID:         taskID,
		EmailID:        account.ID,
		OrgID:          *account.OrganizationID,
		To:             msg.To,
		CC:             msg.CC,
		BCC:            msg.BCC,
		InReplyTo:      msg.InReplyTo,
		References:     msg.References,
		DispatchNonce:  msg.DispatchNonce,
		ThreadID:       msg.ThreadID,
		Subject:        msg.Subject,
		MessageID:      msg.MessageID,
		BodyPlain:      msg.BodyPlain,
		BodyHTML:       bodyHTML,
		IsWarmup:       msg.IsWarmup,
		TrackingInfo:   msg.Tracking,
		WarmupToken:    msg.WarmupToken,
		UnsubscribeURL: msg.UnsubscribeURL,
		Attachments:    msg.Attachments,
		// The name as saved now, so a rename applies to the very next send
		// instead of waiting for the worker's cached identity to be rebuilt.
		FromName: strings.TrimSpace(account.Name),
	}

	// A chosen send-as alias applies to campaign and unibox mail only. Warmup
	// pairs mailboxes by their own addresses and verifies its token against
	// them, so sending warmup as an alias would break the pairing it is
	// meant to prove.
	if msg.IsWarmup {
		params.FromName = account.Name
		if strings.ContainsAny(params.FromName, "\r\n\x00") {
			return errors.New("invalid sender identity")
		}
		if params.FromName == "" {
			params.FromName = account.Email
		}
	} else {
		params.FromEmail = strings.TrimSpace(account.SendAsEmail)
		// Warmup replies are read back in the sending mailbox, so only
		// campaign and unibox mail points replies elsewhere.
		params.ReplyTo = account.ReplyToHeader()
	}

	if s.admission == nil {
		return repository.ErrSendAdmissionDenied
	}
	recipients := append(append(append([]string{}, msg.To...), msg.CC...), msg.BCC...)
	nonce, err := s.admission.ReserveOutbound(ctx, repository.OutboundReservation{
		TaskID: taskID, MailboxID: account.ID, OrganizationID: *account.OrganizationID, WorkerID: *workerID,
		Provider: models.InboxProvider(account.Provider), Recipients: recipients, ManualPlanAllowance: msg.ManualPlanAllowance,
	})
	if err != nil {
		if msg.IsWarmup && msg.DispatchNonce != "" {
			if r, ok := s.admission.(repository.WarmupDispatchRepository); ok {
				if n, nerr := uuid.Parse(msg.DispatchNonce); nerr == nil {
					if derr := r.DeferWarmupDispatch(ctx, taskID, account.ID, *workerID, n, time.Now().Add(5*time.Minute)); derr != nil {
						return fmt.Errorf("%w: defer warmup: %v", ErrSendDispatchUnknown, derr)
					}
					return fmt.Errorf("%w: %v", ErrWarmupDispatchDeferred, err)
				}
			}
		}
		return err
	}
	params.DispatchNonce = nonce.String()

	// Publish send email event to worker
	if err := s.publisher.PublishSendEmail(ctx, *workerID, params); err != nil {
		if errors.Is(err, events.ErrDispatchNotStored) {
			// Warmup settles preparation failures through its existing atomic refund path.
			if msg.IsWarmup {
				return err
			}
			// Persist the preparation stage without putting database or key-provider errors in the campaign log.
			reason := fmt.Errorf("%w: %w", repository.ErrSendNotStarted, events.ErrDispatchNotStored)
			if errors.Is(err, repository.ErrSendAdmissionDenied) {
				reason = repository.ErrSendAdmissionDenied
			}
			releaseCtx, cancel := failurePathContext(ctx)
			defer cancel()
			if releaseErr := s.admission.CancelOutbound(releaseCtx, taskID, account.ID, *workerID, nonce, reason); releaseErr != nil {
				return fmt.Errorf("%w: release unpublished reservation: %v", ErrSendDispatchUnknown, releaseErr)
			}
			return fmt.Errorf("%w: %w", errDispatchReleased, reason)
		}
		return fmt.Errorf("%w: %v", ErrSendDispatchUnknown, err)
	}

	return nil
}

// generateMessageID generates a unique Message-ID header
func generateMessageID(fromEmail string) string {
	// Extract domain from email
	parts := strings.Split(fromEmail, "@")
	domain := "localhost"
	if len(parts) == 2 {
		domain = parts[1]
	}

	// Generate unique ID
	return fmt.Sprintf("<%s@%s>", uuid.New().String(), domain)
}

// HeartbeatChecker reports whether a worker's short-lived heartbeat key is
// present. Satisfied by *cache.Cache (go-redis Exists).
type HeartbeatChecker interface {
	Exists(ctx context.Context, keys ...string) *redis.IntCmd
}

// workerLiveness combines the registry's view of a worker (active, seen in the
// last ten minutes) with its three-minute heartbeat key, so a crashed worker
// stops receiving sends within minutes rather than at the end of the registry
// window. A heartbeat lookup error fails open to the registry's answer: a
// cache blip must not stop every send.
type workerLiveness struct {
	repo      WorkerLiveness
	heartbeat HeartbeatChecker
}

func (w *workerLiveness) SupportsWarmupSendProtocol(ctx context.Context, id uuid.UUID) (bool, error) {
	repo, ok := w.repo.(interface {
		SupportsWarmupSendProtocol(context.Context, uuid.UUID) (bool, error)
	})
	if !ok {
		return false, errors.New("worker capability unavailable")
	}
	return repo.SupportsWarmupSendProtocol(ctx, id)
}

// NewWorkerLiveness builds the liveness check Send uses. heartbeat may be nil.
func NewWorkerLiveness(repo WorkerLiveness, heartbeat HeartbeatChecker) WorkerLiveness {
	return &workerLiveness{repo: repo, heartbeat: heartbeat}
}

func (l *workerLiveness) IsWorkerLive(ctx context.Context, workerID uuid.UUID) (bool, error) {
	live, err := l.repo.IsWorkerLive(ctx, workerID)
	if err != nil || !live {
		return live, err
	}
	if l.heartbeat == nil {
		return true, nil
	}
	n, herr := l.heartbeat.Exists(ctx, "worker:heartbeat:"+workerID.String()).Result()
	if herr != nil {
		return true, nil
	}
	return n > 0, nil
}

// instanceExecuted reports a legacy mailbox whose credential stayed on its linked instance.
func (s *tasksService) instanceExecuted(ctx context.Context, accountID uuid.UUID) (bool, error) {
	probe, ok := s.emailRepo.(interface {
		InstanceExecuted(context.Context, uuid.UUID) (bool, error)
	})
	if !ok {
		return false, nil
	}
	return probe.InstanceExecuted(ctx, accountID)
}

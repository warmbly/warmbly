package jobs

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/models"
)

// StartWarmupEngagementPoller drains due delayed-engagement rows and publishes
// them to the worker. This is the durable replacement for the worker's old
// in-process dwell timer: because the schedule lives in Postgres, a worker (or
// consumer) restart can no longer drop the delayed read/important/star signals.
func (s *JobsService) StartWarmupEngagementPoller(ctx context.Context, interval time.Duration) {
	if s.WarmupEngagementRepo == nil || s.Publisher == nil {
		return
	}
	jobrun.Loop(ctx, "warmup_engagement_poller", interval, false, s.drainDueEngagements)
}

func (s *JobsService) drainDueEngagements(ctx context.Context) error {
	cctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()

	// Re-resolving the worker at fire time needs the mailbox, so claim nothing without it.
	if s.EmailRepository == nil {
		return nil
	}
	due, err := s.WarmupEngagementRepo.ClaimDuePendingEngagements(cctx, 200)
	if err != nil {
		return fmt.Errorf("warmup engagement poller: claim: %w", err)
	}

	var failures []error
	for _, p := range due {
		var action models.WarmupEmailAction
		if err := json.Unmarshal(p.Payload, &action); err != nil {
			log.Warn().Err(err).Str("id", p.ID.String()).Msg("warmup engagement poller: bad payload, dropping")
			failures = append(failures, s.WarmupEngagementRepo.CompletePendingEngagement(cctx, p.ID))
			continue
		}

		// Re-resolve the worker at fire time so a mid-dwell reassignment routes
		// to the current worker (the payload deliberately doesn't bake one in).
		account, xerr := s.EmailRepository.GetByID(cctx, action.EmailID)
		if xerr != nil && xerr.Code != errx.NotFound {
			failures = append(failures, xerr)
			continue
		}
		workerID, routable := s.warmupActionWorker(cctx, account)
		if xerr != nil || !routable || account.Status != "active" {
			// Mailbox gone, unassigned or inactive: drop (best-effort low-stakes engagement).
			failures = append(failures, s.WarmupEngagementRepo.CompletePendingEngagement(cctx, p.ID))
			continue
		}
		action.Actions = account.PermittedWarmupActions(action.Actions)
		if len(action.Actions) == 0 {
			failures = append(failures, s.WarmupEngagementRepo.CompletePendingEngagement(cctx, p.ID))
			continue
		}

		action.DelaySeconds = 0 // dwell already elapsed; run immediately
		// A failed publish keeps the row, which comes due again when its lease ends.
		if err := s.Publisher.PublishWarmupAction(cctx, workerID, &action); err != nil {
			failures = append(failures, fmt.Errorf("warmup engagement poller: publish %s: %w", p.ID, err))
			continue
		}
		failures = append(failures, s.WarmupEngagementRepo.CompletePendingEngagement(cctx, p.ID))
	}
	return errors.Join(failures...)
}

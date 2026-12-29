package jobs

import (
	"context"
	"errors"
	"time"

	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/models"
)

const (
	grantParkTimeout     = 10 * time.Second
	grantRecoveryEvery   = 30 * time.Second
	grantRecoveryBatch   = 50
	grantRecoveryTimeout = 2 * time.Minute
)

func (s *JobsService) HandleTokenUpdate(ctx context.Context, e *models.JobEventTokenUpdate) error {
	if e.SealedTokens == "" {
		return s.EmailRepository.RefreshWorkerBoxToken(ctx, e.EmailID, e.AccessToken, e.RefreshToken, e.ExpiresAt)
	}
	err := s.EmailRepository.RefreshBoxTokenSealed(ctx, e.EmailID, e.SealedTokens, e.ExpiresAt)
	if err == nil || s.GrantRecovery == nil {
		return err
	}
	// Bus redelivery gives up within seconds, so the token is kept, still sealed, until its key answers.
	parkCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), grantParkTimeout)
	defer cancel()
	if perr := s.GrantRecovery.ParkGrant(parkCtx, e.EmailID, e.SealedTokens, e.ExpiresAt); perr != nil {
		return errors.Join(err, perr)
	}
	log.Warn().Err(err).Str("email_id", e.EmailID.String()).Msg("could not store a refreshed token; parked it sealed to retry")
	return nil
}

// StartGrantRecovery writes parked refreshed tokens to their mailboxes once they can be opened.
func (s *JobsService) StartGrantRecovery(ctx context.Context) {
	if s.GrantRecovery == nil {
		return
	}
	jobrun.Loop(ctx, "mailbox_grant_recovery", grantRecoveryEvery, true, func(ctx context.Context) error {
		batchCtx, cancel := context.WithTimeout(ctx, grantRecoveryTimeout)
		defer cancel()
		recovered, failed, err := s.GrantRecovery.RecoverGrants(batchCtx, grantRecoveryBatch)
		if recovered > 0 || failed > 0 {
			log.Info().Int("recovered", recovered).Int("waiting", failed).Msg("mailbox credentials: retried parked refreshed tokens")
		}
		return err
	})
}

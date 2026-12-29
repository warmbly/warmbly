package worker

import (
	"context"
	"errors"

	"github.com/warmbly/warmbly/internal/app/mailcred"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
	"golang.org/x/oauth2"
)

var errNoGrantRecovery = errors.New("no control plane client to park a refreshed token with")

// grantKeeper holds the key a mailbox was opened with, so sealing its refreshed tokens never waits on the key service.
type grantKeeper struct {
	key      *mailcred.DeliveryKey
	recovery repository.GrantRecoveryClient
}

func (g *grantKeeper) SealGrant(ctx context.Context, token *oauth2.Token) (string, error) {
	return g.key.SealToken(ctx, token)
}

func (g *grantKeeper) ParkGrant(ctx context.Context, update *models.JobEventTokenUpdate) error {
	if g.recovery == nil {
		return errNoGrantRecovery
	}
	return g.recovery.ParkGrant(ctx, models.GrantRecoveryRequest{
		EmailID: update.EmailID, SealedTokens: update.SealedTokens, ExpiresAt: update.ExpiresAt,
	})
}

// openSealedSecrets restores credentials sealed under the mailbox's delivery key and keeps that key for its refreshed tokens.
func (w *WorkerService) openSealedSecrets(ctx context.Context, e *models.AddWorkerEmail) error {
	if e.SealedSecrets == "" {
		return nil
	}
	key, err := mailcred.DeliveryKeyFor(ctx, w.CipherService, e.OrganizationID, e.ID, e.SealedSecrets)
	if err != nil {
		return err
	}
	if err := key.OpenAddEmail(ctx, e); err != nil {
		return err
	}
	e.Grants = &grantKeeper{key: key, recovery: w.GrantRecovery}
	return nil
}

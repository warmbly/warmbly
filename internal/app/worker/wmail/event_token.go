package wmail

import (
	"context"
	"errors"
	"time"

	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/models"
	"golang.org/x/oauth2"
)

var errNoGrantKeeper = errors.New("mailbox arrived sealed but holds no key to seal its refreshed token")

// grantParkTimeout bounds handing a sealed token to the control plane when the event bus did not take it.
const grantParkTimeout = 15 * time.Second

// grantState tracks which token the control plane has been told about; lifecycleMu guards it.
type grantState struct {
	loaded      string        // access token the mailbox was loaded with
	reported    string        // access token last handed over
	undelivered *oauth2.Token // refreshed token nobody has accepted yet
}

// onTokenUpdate reports a refreshed token. The token source offers its current token again on every request, so an error here is retried.
func (w *WMail) onTokenUpdate(token *oauth2.Token) error {
	w.lifecycleMu.Lock()
	defer w.lifecycleMu.Unlock()
	if w.stopped {
		return nil
	}
	sealed := false
	var keeper models.GrantKeeper
	if data := w.executionData; data != nil && !data.Brokered {
		previous := ExecutionKey(data)
		if data.Google != nil {
			data.Google.Token = token
		}
		if data.Graph != nil {
			data.Graph.Token = token
		}
		w.executionKeys = map[[32]byte]struct{}{w.initialExecutionKey: {}, previous: {}, ExecutionKey(data): {}}
		sealed, keeper = data.SealedSecrets != "", data.Grants
	}
	update := &models.JobEventTokenUpdate{UserID: w.UserID, EmailID: w.ID, ExpiresAt: token.Expiry}
	var err error
	if sealed {
		err = w.reportSealedGrant(update, token, keeper)
	} else {
		update.AccessToken, update.RefreshToken = token.AccessToken, token.RefreshToken
		err = w.onEvent(models.JobEventTypeTokenUpdate, update)
	}
	if err != nil {
		w.grant.undelivered = token
		return err
	}
	w.grant.reported, w.grant.undelivered = token.AccessToken, nil
	return nil
}

// reportSealedGrant sends a refreshed token sealed, over the event bus or else straight to the control plane. It never sends one in the clear.
func (w *WMail) reportSealedGrant(update *models.JobEventTokenUpdate, token *oauth2.Token, keeper models.GrantKeeper) error {
	if keeper == nil {
		return errNoGrantKeeper
	}
	ctx, cancel := context.WithTimeout(context.Background(), grantParkTimeout)
	defer cancel()
	sealed, err := keeper.SealGrant(ctx, token)
	if err != nil {
		log.Warn().Err(err).Str("email_id", w.ID.String()).Msg("could not seal a refreshed token; keeping it in memory to retry")
		return err
	}
	update.SealedTokens = sealed
	busErr := w.onEvent(models.JobEventTypeTokenUpdate, update)
	if busErr == nil {
		return nil
	}
	parkCtx, parkCancel := context.WithTimeout(context.Background(), grantParkTimeout)
	defer parkCancel()
	if err := keeper.ParkGrant(parkCtx, update); err != nil {
		log.Warn().Err(err).AnErr("bus_error", busErr).Str("email_id", w.ID.String()).
			Msg("could not hand over a refreshed token; keeping it in memory to retry")
		return errors.Join(busErr, err)
	}
	log.Info().AnErr("bus_error", busErr).Str("email_id", w.ID.String()).Msg("event bus did not take a refreshed token; parked it sealed with the control plane")
	return nil
}

// ApplyCredentialDelivery takes a republished ADD_EMAIL's delivery protection for a mailbox that is already loaded.
func (w *WMail) ApplyCredentialDelivery(data *models.AddWorkerEmail) {
	w.lifecycleMu.Lock()
	defer w.lifecycleMu.Unlock()
	if w.executionData == nil || data.Brokered {
		return
	}
	w.executionData.SealedSecrets, w.executionData.Grants = data.SealedSecrets, data.Grants
}

// oauthTokenOf returns the token an ADD_EMAIL carries for the mailbox to refresh itself, or nil.
func oauthTokenOf(data *models.AddWorkerEmail) *oauth2.Token {
	switch {
	case data.Brokered:
		return nil
	case data.Type == models.InboxProviderGoogle && data.Google != nil:
		return data.Google.Token
	case data.Type == models.InboxProviderOutlook && data.Graph != nil:
		return data.Graph.Token
	}
	return nil
}

func accessTokenOf(data *models.AddWorkerEmail) string {
	if t := oauthTokenOf(data); t != nil {
		return t.AccessToken
	}
	return ""
}

// carryGrant hands an undelivered refreshed token to the replacement, unless the control plane holds a token this mailbox never had.
func (w *WMail) carryGrant(data *models.AddWorkerEmail) {
	w.lifecycleMu.Lock()
	defer w.lifecycleMu.Unlock()
	incoming := oauthTokenOf(data)
	if w.grant.undelivered == nil || incoming == nil || incoming.AccessToken == "" {
		return
	}
	if incoming.AccessToken != w.grant.loaded && incoming.AccessToken != w.grant.reported {
		return
	}
	if data.Type == models.InboxProviderGoogle {
		g := *data.Google
		g.Token = w.grant.undelivered
		data.Google = &g
		return
	}
	g := *data.Graph
	g.Token = w.grant.undelivered
	data.Graph = &g
}

// inheritGrantState keeps an undelivered token recoverable when its replacement is itself replaced.
func (w *WMail) inheritGrantState(old *WMail) {
	old.lifecycleMu.Lock()
	previous := old.grant
	old.lifecycleMu.Unlock()
	if previous.undelivered == nil {
		return
	}
	known := previous.reported
	if known == "" {
		known = previous.loaded
	}
	w.lifecycleMu.Lock()
	defer w.lifecycleMu.Unlock()
	if w.grant.loaded == previous.undelivered.AccessToken && w.grant.reported == "" {
		w.grant.reported = known
		if w.grant.undelivered == nil {
			w.grant.undelivered = previous.undelivered
		}
	}
}

// Package applegrant keeps the Apple refresh token behind each Sign in with
// Apple account and revokes it at Apple once the account is deleted.
package applegrant

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/appleauth"
	"github.com/warmbly/warmbly/internal/repository"
)

const (
	captureTimeout = 20 * time.Second
	// A sign-in waits on this one, so it gives up sooner.
	holdTimeout   = 5 * time.Second
	sweepInterval = 5 * time.Minute
	sweepBatch    = 50
	// maxAttempts, an hour longer each time, spans a little over two days.
	maxAttempts = 10
)

// Client is one Apple client (the app's bundle ID or the web Services ID);
// *appleauth.Client is the production implementation.
type Client interface {
	ExchangeCode(ctx context.Context, code, redirectURI string) (*appleauth.TokenResponse, error)
	RevokeRefreshToken(ctx context.Context, refreshToken string) error
}

// Sealer seals values under the instance key; satisfied by *encrypt.Encrypter.
type Sealer interface {
	Encrypt(plaintext string) (string, error)
	Decrypt(sealed string) (string, error)
}

// Service stores and revokes Apple refresh tokens.
type Service struct {
	repo     repository.AppleSignInTokenRepository
	sealer   Sealer
	nativeID string
	webID    string
	clients  map[string]Client
}

// New builds the service. native or web may be nil when that client is not configured.
func New(repo repository.AppleSignInTokenRepository, sealer Sealer, nativeID string, native Client, webID string, web Client) *Service {
	s := &Service{repo: repo, sealer: sealer, nativeID: nativeID, webID: webID, clients: map[string]Client{}}
	if web != nil {
		s.clients[webID] = web
	}
	if native != nil {
		s.clients[nativeID] = native
	}
	return s
}

// CaptureNative trades the app's one-time authorization code for a refresh
// token and keeps it when Apple issued it for subject, the verified identity.
// It runs in the background: a sign-in never waits on it.
func (s *Service) CaptureNative(ctx context.Context, userID uuid.UUID, subject, code string) {
	client := s.clients[s.nativeID]
	if client == nil || code == "" {
		return
	}
	go func() {
		defer func() {
			if r := recover(); r != nil {
				errs.Recover(r)
			}
		}()
		ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), captureTimeout)
		defer cancel()
		s.saveSealed(ctx, userID, s.nativeID, s.exchangeNative(ctx, client, subject, code))
	}()
}

// exchangeNative returns the sealed refresh token Apple issued subject for the
// app's code, or "".
func (s *Service) exchangeNative(ctx context.Context, client Client, subject, code string) string {
	// A native code was issued without a redirect URI, so none is sent.
	tokens, err := client.ExchangeCode(ctx, code, "")
	if err != nil {
		if !errors.Is(err, appleauth.ErrInvalidGrant) {
			errs.CaptureException(fmt.Errorf("apple sign-in code exchange: %w", err))
		}
		return ""
	}
	if subject == "" || tokens.Subject() != subject {
		return ""
	}
	return s.Hold(tokens.RefreshToken)
}

// HoldNative trades the app's code at once, because it expires sooner than the
// account may take to confirm, and returns the refresh token sealed.
func (s *Service) HoldNative(ctx context.Context, subject, code string) string {
	client := s.clients[s.nativeID]
	if client == nil || code == "" {
		return ""
	}
	ctx, cancel := context.WithTimeout(ctx, holdTimeout)
	defer cancel()
	return s.exchangeNative(ctx, client, subject, code)
}

// SaveWeb keeps the refresh token the browser flow already received.
func (s *Service) SaveWeb(ctx context.Context, userID uuid.UUID, refreshToken string) {
	s.save(ctx, userID, s.webID, refreshToken)
}

// Hold seals a browser sign-in's refresh token while its account is still to be
// confirmed; "" when there is nothing to keep.
func (s *Service) Hold(refreshToken string) string {
	if refreshToken == "" {
		return ""
	}
	sealed, err := s.sealer.Encrypt(refreshToken)
	if err != nil {
		errs.CaptureException(fmt.Errorf("seal apple sign-in token: %w", err))
		return ""
	}
	return sealed
}

// SaveHeld keeps a token Hold or HoldNative sealed, once the account is confirmed.
func (s *Service) SaveHeld(ctx context.Context, userID uuid.UUID, sealed string, native bool) {
	clientID := s.webID
	if native {
		clientID = s.nativeID
	}
	s.saveSealed(ctx, userID, clientID, sealed)
}

func (s *Service) save(ctx context.Context, userID uuid.UUID, clientID, refreshToken string) {
	s.saveSealed(ctx, userID, clientID, s.Hold(refreshToken))
}

func (s *Service) saveSealed(ctx context.Context, userID uuid.UUID, clientID, sealed string) {
	if sealed == "" || clientID == "" || userID == uuid.Nil {
		return
	}
	if err := s.repo.Save(ctx, userID, clientID, sealed); err != nil {
		errs.CaptureException(fmt.Errorf("save apple sign-in token: %w", err))
	}
}

// Start revokes the tokens of deleted accounts until ctx ends.
func (s *Service) Start(ctx context.Context) {
	jobrun.Loop(ctx, "apple_sign_in_revocation", sweepInterval, true, s.RevokeOwnerless)
}

// RevokeOwnerless revokes every due token whose account is gone.
func (s *Service) RevokeOwnerless(ctx context.Context) error {
	// Tokens of a client that is not configured wait for it instead of using up their attempts.
	tokens, err := s.repo.ListOwnerless(ctx, slices.Collect(maps.Keys(s.clients)), sweepBatch)
	if err != nil {
		return fmt.Errorf("list apple sign-in tokens to revoke: %w", err)
	}
	var failures []error
	for _, t := range tokens {
		if err := s.revoke(ctx, t); err != nil {
			failures = append(failures, err)
		}
	}
	return errors.Join(failures...)
}

func (s *Service) revoke(ctx context.Context, t repository.AppleSignInToken) error {
	err := s.revokeAtApple(ctx, t)
	if err == nil {
		return s.repo.Delete(ctx, t.ID)
	}
	if t.Attempts+1 >= maxAttempts {
		errs.CaptureException(fmt.Errorf("apple sign-in revocation given up after %d attempts: %w", t.Attempts+1, err))
		return s.repo.Delete(ctx, t.ID)
	}
	log.Warn().Err(err).Str("token_id", t.ID.String()).Msg("apple sign-in revocation will be retried")
	return s.repo.Postpone(ctx, t.ID, time.Now().Add(time.Duration(t.Attempts+1)*time.Hour))
}

func (s *Service) revokeAtApple(ctx context.Context, t repository.AppleSignInToken) error {
	client := s.clients[t.ClientID]
	if client == nil {
		return errors.New("the Apple client the token was issued to is not configured")
	}
	plain, err := s.sealer.Decrypt(t.Sealed)
	if err != nil {
		return fmt.Errorf("open apple sign-in token: %w", err)
	}
	return client.RevokeRefreshToken(ctx, plain)
}

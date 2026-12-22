package repository

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/app/mailcred"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"golang.org/x/oauth2"
)

// GrantRecoveryRepository keeps refreshed mailbox tokens, exactly as the worker sealed them, until they can be stored.
type GrantRecoveryRepository interface {
	// ParkGrant keeps the newest sealed token per mailbox; one for a mailbox that is gone is discarded.
	ParkGrant(ctx context.Context, emailID uuid.UUID, sealed string, expiresAt time.Time) error
	// RecoverGrants retries up to limit due tokens and reports how many were settled and how many still wait.
	RecoverGrants(ctx context.Context, limit int) (settled, waiting int, err error)
}

// NewGrantRecoveryRepository builds the recovery store over the mailbox credential sealer.
func NewGrantRecoveryRepository(d *db.DB, creds *mailcred.Sealer) GrantRecoveryRepository {
	return &emailRepository{DB: d, Creds: creds}
}

// A refresh happens only once the previous access token has expired, so within one consent a later expiry is the newer token.
const parkGrantQuery = `
	INSERT INTO mailbox_grant_recovery AS r (email_account_id, sealed_token, expires_at)
	SELECT id, $2, $3 FROM email_accounts WHERE id = $1
	ON CONFLICT (email_account_id) DO UPDATE
	SET sealed_token = EXCLUDED.sealed_token, expires_at = EXCLUDED.expires_at, parked_at = now()
	WHERE r.expires_at <= EXCLUDED.expires_at
	   OR EXISTS (SELECT 1 FROM email_accounts_oauth o WHERE o.email_account_id = r.email_account_id AND o.updated_at > r.parked_at)`

func (r *emailRepository) ParkGrant(ctx context.Context, emailID uuid.UUID, sealed string, expiresAt time.Time) error {
	if sealed == "" {
		return errors.New("no sealed token to park")
	}
	if _, err := r.DB.Exec(ctx, parkGrantQuery, emailID, sealed, expiresAt); err != nil {
		db.CaptureError(err, parkGrantQuery, nil, "park-grant")
		return err
	}
	return nil
}

const claimParkedGrantsQuery = `
	UPDATE mailbox_grant_recovery
	SET attempts = attempts + 1,
	    next_attempt_at = now() + LEAST(interval '15 minutes', interval '30 seconds' * power(2, LEAST(attempts, 10)))
	WHERE email_account_id IN (
		SELECT email_account_id FROM mailbox_grant_recovery
		WHERE next_attempt_at <= now() ORDER BY next_attempt_at LIMIT $1 FOR UPDATE SKIP LOCKED)
	RETURNING email_account_id, sealed_token, attempts`

// A consent given or a token stored since the park wins; updated_at moves only with a new consent.
const applyParkedGrantQuery = `
	WITH parked AS (
		DELETE FROM mailbox_grant_recovery WHERE email_account_id = $1 AND sealed_token = $2
		RETURNING email_account_id, expires_at, parked_at)
	UPDATE email_accounts_oauth o
	SET access_token = $3, refresh_token = $4, expires_at = parked.expires_at
	FROM parked
	WHERE o.email_account_id = parked.email_account_id AND o.oauth_app_id IS NULL
	  AND o.updated_at <= parked.parked_at AND o.expires_at < parked.expires_at`

func (r *emailRepository) RecoverGrants(ctx context.Context, limit int) (int, int, error) {
	rows, err := r.DB.Query(ctx, claimParkedGrantsQuery, limit)
	if err != nil {
		db.CaptureError(err, claimParkedGrantsQuery, nil, "query")
		return 0, 0, err
	}
	type parkedGrant struct {
		ID       uuid.UUID
		Sealed   string
		Attempts int
	}
	due, err := pgx.CollectRows(rows, pgx.RowToStructByPos[parkedGrant])
	if err != nil {
		return 0, 0, err
	}
	settled, waiting := 0, 0
	for _, g := range due {
		if err := r.applyParkedGrant(ctx, g.ID, g.Sealed); err != nil {
			if ctx.Err() != nil {
				return settled, waiting, ctx.Err()
			}
			log.Warn().Err(err).Str("email_id", g.ID.String()).Int("attempts", g.Attempts).
				Msg("mailbox credentials: a parked refreshed token still cannot be stored; it stays parked")
			waiting++
			continue
		}
		settled++
	}
	return settled, waiting, nil
}

func (r *emailRepository) applyParkedGrant(ctx context.Context, id uuid.UUID, parked string) error {
	orgID, err := r.mailboxOrganization(ctx, id)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil // the parked row goes with the mailbox
	}
	if err != nil {
		return err
	}
	token, err := r.openSealedGrant(ctx, orgID, id, parked)
	if err != nil {
		return err
	}
	stored, err := r.sealTokens(ctx, orgID, id, token.AccessToken, token.RefreshToken)
	if err != nil {
		return err
	}
	tag, err := r.DB.Exec(ctx, applyParkedGrantQuery, id, parked, stored[0], stored[1])
	if err != nil {
		db.CaptureError(err, applyParkedGrantQuery, nil, "apply-parked-grant")
		return err
	}
	if tag.RowsAffected() == 0 {
		log.Info().Str("email_id", id.String()).Msg("mailbox credentials: a parked refreshed token was already superseded")
	}
	return nil
}

// openSealedGrant opens a refreshed token under the delivery key it names.
func (r *emailRepository) openSealedGrant(ctx context.Context, orgID *uuid.UUID, id uuid.UUID, sealed string) (*oauth2.Token, error) {
	if r.Creds == nil {
		return nil, mailcred.ErrNoKey
	}
	key, err := mailcred.DeliveryKeyFor(ctx, r.Creds.Orgs, orgID, id, sealed)
	if err != nil {
		return nil, err
	}
	v, err := key.Open(ctx, sealed)
	if err != nil {
		return nil, err
	}
	if v.Token == nil {
		return nil, errors.New("sealed token update carries no token")
	}
	return v.Token, nil
}

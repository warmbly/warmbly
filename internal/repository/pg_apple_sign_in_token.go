package repository

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// AppleSignInToken is a sealed Apple refresh token and the client it was issued to.
type AppleSignInToken struct {
	ID       uuid.UUID
	ClientID string
	Sealed   string
	Attempts int
}

// AppleSignInTokenRepository keeps one Apple refresh token per user and client,
// for the revocation that follows an account deletion.
type AppleSignInTokenRepository interface {
	Save(ctx context.Context, userID uuid.UUID, clientID, sealed string) error
	// ListOwnerless returns tokens of these clients whose account is gone and whose next attempt is due.
	ListOwnerless(ctx context.Context, clientIDs []string, limit int) ([]AppleSignInToken, error)
	Delete(ctx context.Context, id uuid.UUID) error
	Postpone(ctx context.Context, id uuid.UUID, until time.Time) error
}

type appleSignInTokenRepository struct {
	db *pgxpool.Pool
}

func NewAppleSignInTokenRepository(db *pgxpool.Pool) AppleSignInTokenRepository {
	return &appleSignInTokenRepository{db: db}
}

func (r *appleSignInTokenRepository) Save(ctx context.Context, userID uuid.UUID, clientID, sealed string) error {
	_, err := r.db.Exec(ctx, `
		INSERT INTO apple_sign_in_tokens (user_id, client_id, refresh_token_sealed)
		VALUES ($1, $2, $3)
		ON CONFLICT (user_id, client_id) DO UPDATE
			SET refresh_token_sealed = EXCLUDED.refresh_token_sealed, updated_at = NOW()`, userID, clientID, sealed)
	return err
}

func (r *appleSignInTokenRepository) ListOwnerless(ctx context.Context, clientIDs []string, limit int) ([]AppleSignInToken, error) {
	rows, err := r.db.Query(ctx, `
		SELECT id, client_id, refresh_token_sealed, attempts FROM apple_sign_in_tokens
		 WHERE user_id IS NULL AND next_attempt_at <= NOW() AND client_id = ANY($1)
		 ORDER BY next_attempt_at LIMIT $2`, clientIDs, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (AppleSignInToken, error) {
		var t AppleSignInToken
		err := row.Scan(&t.ID, &t.ClientID, &t.Sealed, &t.Attempts)
		return t, err
	})
}

func (r *appleSignInTokenRepository) Delete(ctx context.Context, id uuid.UUID) error {
	_, err := r.db.Exec(ctx, `DELETE FROM apple_sign_in_tokens WHERE id = $1`, id)
	return err
}

func (r *appleSignInTokenRepository) Postpone(ctx context.Context, id uuid.UUID, until time.Time) error {
	_, err := r.db.Exec(ctx, `
		UPDATE apple_sign_in_tokens SET attempts = attempts + 1, next_attempt_at = $2, updated_at = NOW()
		 WHERE id = $1`, id, until)
	return err
}

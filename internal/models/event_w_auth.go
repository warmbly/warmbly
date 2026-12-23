package models

import (
	"context"
	"time"

	"github.com/google/uuid"
	"golang.org/x/oauth2"
)

type AuthType int

const (
	AuthPlain AuthType = iota
	AuthOAuth2
)

type JobEventTokenUpdate struct {
	UserID       uuid.UUID `json:"user_id" avro:"user_id"`
	EmailID      uuid.UUID `json:"email_id" avro:"email_id"`
	AccessToken  string    `json:"access_token" avro:"access_token"`
	RefreshToken string    `json:"refresh_token" avro:"refresh_token"`
	ExpiresAt    time.Time `json:"expires_at" avro:"expires_at"`
	// SealedTokens holds the refreshed token sealed under the mailbox's
	// delivery key, and the plaintext fields are then empty.
	SealedTokens string `json:"sealed_tokens,omitempty" avro:"sealed_tokens"`
}

// GrantKeeper protects a mailbox's refreshed token between the worker and the control plane.
type GrantKeeper interface {
	// SealGrant seals the token with the key the mailbox was opened with.
	SealGrant(ctx context.Context, token *oauth2.Token) (string, error)
	// ParkGrant stores an already sealed update durably with the control plane, without the event bus.
	ParkGrant(ctx context.Context, update *JobEventTokenUpdate) error
}

// GrantRecoveryRequest is a sealed refreshed token a worker hands the control plane directly.
type GrantRecoveryRequest struct {
	EmailID      uuid.UUID `json:"email_id"`
	SealedTokens string    `json:"sealed_tokens"`
	ExpiresAt    time.Time `json:"expires_at"`
}

package mailcred

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/models"
	"golang.org/x/oauth2"
)

// DeliveryMode chooses which mailboxes have their credentials sealed on the event bus.
type DeliveryMode string

const (
	// DeliveryInherit seals what MAILBOX_CREDENTIALS_SEALING already seals for workers.
	DeliveryInherit DeliveryMode = "inherit"
	// DeliverySealed seals every mailbox's credentials, whatever key they are stored under.
	DeliverySealed DeliveryMode = "sealed"
)

// EnvDelivery is the setting that selects the DeliveryMode.
const EnvDelivery = "MAILBOX_CREDENTIALS_DELIVERY"

// MailboxKeyPrefix marks a payload sealed under the mailbox's own delivery key; base64 never contains ':'.
const MailboxKeyPrefix = "mbx1:"

var errNoDeliveryKeys = errors.New("mailbox credential delivery key service unavailable")

// DeliveryModeFromEnv reads MAILBOX_CREDENTIALS_DELIVERY, treating empty as DeliveryInherit.
func DeliveryModeFromEnv() (DeliveryMode, error) {
	switch m := DeliveryMode(strings.ToLower(strings.TrimSpace(os.Getenv(EnvDelivery)))); m {
	case "", DeliveryInherit:
		return DeliveryInherit, nil
	case DeliverySealed:
		return m, nil
	}
	return "", fmt.Errorf("%s must be %q or %q", EnvDelivery, DeliveryInherit, DeliverySealed)
}

// DeliveryKey seals and opens one mailbox's credentials on their way to and from its worker.
type DeliveryKey struct {
	cipher *cipher.Cipher
	// mailbox is set when the key belongs to a mailbox with no organization.
	mailbox bool
}

func deliveryKey(ctx context.Context, keys cipher.CipherService, scope uuid.UUID, mailbox bool) (*DeliveryKey, error) {
	if keys == nil {
		return nil, errNoDeliveryKeys
	}
	if scope == uuid.Nil {
		return nil, errors.New("sealed mailbox credentials name no key")
	}
	c, err := keys.Cipher(ctx, scope)
	if err != nil {
		return nil, err
	}
	return &DeliveryKey{cipher: c, mailbox: mailbox}, nil
}

// NewDeliveryKey resolves the key a mailbox's credentials travel under: its organization's, or its own when it has none.
func NewDeliveryKey(ctx context.Context, keys cipher.CipherService, orgID *uuid.UUID, mailboxID uuid.UUID) (*DeliveryKey, error) {
	if orgID != nil && *orgID != uuid.Nil {
		return deliveryKey(ctx, keys, *orgID, false)
	}
	return deliveryKey(ctx, keys, mailboxID, true)
}

// DeliveryKeyFor resolves the key a sealed payload names.
func DeliveryKeyFor(ctx context.Context, keys cipher.CipherService, orgID *uuid.UUID, mailboxID uuid.UUID, sealed string) (*DeliveryKey, error) {
	if strings.HasPrefix(sealed, MailboxKeyPrefix) {
		return deliveryKey(ctx, keys, mailboxID, true)
	}
	if orgID == nil {
		return nil, errors.New("organization-sealed credentials for a mailbox with no organization")
	}
	return deliveryKey(ctx, keys, *orgID, false)
}

func (k *DeliveryKey) mark(sealed string) string {
	if k.mailbox && sealed != "" {
		return MailboxKeyPrefix + sealed
	}
	return sealed
}

// SealToken seals a refreshed token for the control plane.
func (k *DeliveryKey) SealToken(ctx context.Context, token *oauth2.Token) (string, error) {
	sealed, err := SealWorkerSecrets(ctx, k.cipher, &WorkerSecrets{Token: token})
	if err != nil {
		return "", err
	}
	return k.mark(sealed), nil
}

// Open opens a payload sealed under this key.
func (k *DeliveryKey) Open(ctx context.Context, sealed string) (*WorkerSecrets, error) {
	return OpenWorkerSecrets(ctx, k.cipher, sealed)
}

// SealAddEmail seals an ADD_EMAIL's credentials under this key.
func (k *DeliveryKey) SealAddEmail(ctx context.Context, e *models.AddWorkerEmail) error {
	if err := SealAddEmail(ctx, k.cipher, e); err != nil {
		return err
	}
	e.SealedSecrets = k.mark(e.SealedSecrets)
	return nil
}

// OpenAddEmail restores the credentials sealed under this key.
func (k *DeliveryKey) OpenAddEmail(ctx context.Context, e *models.AddWorkerEmail) error {
	return OpenAddEmail(ctx, k.cipher, e)
}

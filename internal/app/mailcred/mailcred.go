// Package mailcred seals mailbox credentials (SMTP/IMAP logins, OAuth tokens)
// at rest. New values go under the organization's KMS-wrapped data key; values
// sealed under the instance CREDENTIALS_ENCRYPTION_KEY stay readable.
package mailcred

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/observability/legacysecret"
	"github.com/warmbly/warmbly/internal/pkg/encrypt"
)

// OrgPrefix marks a value sealed under the organization data key; instance ciphertext is hex and never contains ':'.
const OrgPrefix = "dek1:"

// Mode chooses which key new mailbox credentials are sealed under.
type Mode string

const (
	// ModeInstance seals under CREDENTIALS_ENCRYPTION_KEY and ships plaintext to workers.
	ModeInstance Mode = "instance"
	// ModeOrganization seals under the organization data key, at rest and on the bus.
	ModeOrganization Mode = "organization"
)

// EnvMode is the setting that selects the Mode.
const EnvMode = "MAILBOX_CREDENTIALS_SEALING"

// ErrNoKey is returned when the key a value needs is not configured.
var ErrNoKey = errors.New("mailbox credential key not configured (set CREDENTIALS_ENCRYPTION_KEY)")

var errNoOrgKey = errors.New("organization key unavailable")

// ParseMode reads a Mode, treating empty as ModeInstance.
func ParseMode(v string) (Mode, error) {
	switch Mode(strings.ToLower(strings.TrimSpace(v))) {
	case "", ModeInstance:
		return ModeInstance, nil
	case ModeOrganization:
		return ModeOrganization, nil
	}
	return "", fmt.Errorf("%s must be %q or %q", EnvMode, ModeInstance, ModeOrganization)
}

// ModeFromEnv reads MAILBOX_CREDENTIALS_SEALING.
func ModeFromEnv() (Mode, error) {
	return ParseMode(os.Getenv(EnvMode))
}

// IsOrgSealed reports whether a stored value is sealed under an organization data key.
func IsOrgSealed(stored string) bool {
	return strings.HasPrefix(stored, OrgPrefix) && !IsInstanceBound(stored)
}

// sealOrg seals plain under an organization cipher, unbound.
func sealOrg(ctx context.Context, c *cipher.Cipher, plain string) (string, error) {
	sealed, err := c.Encrypt(ctx, plain)
	if err != nil {
		return "", err
	}
	return OrgPrefix + sealed, nil
}

// OpenWith opens a stored value of any format; orgCipher is only consulted for an organization-sealed value.
// A bound value opens only in the slot it was sealed for.
func OpenWith(ctx context.Context, orgCipher *cipher.Cipher, instance *encrypt.Encrypter, slot Slot, stored string) (string, error) {
	if IsBound(stored) {
		return openBound(orgCipher, instance, slot, stored)
	}
	if IsOrgSealed(stored) {
		body := strings.TrimPrefix(stored, OrgPrefix)
		if body == "" {
			return "", nil
		}
		if orgCipher == nil {
			return "", errNoOrgKey
		}
		return orgCipher.Decrypt(ctx, body)
	}
	if instance == nil {
		return "", ErrNoKey
	}
	return instance.Decrypt(stored)
}

func openBound(orgCipher *cipher.Cipher, instance *encrypt.Encrypter, slot Slot, stored string) (string, error) {
	scope, err := slot.scope()
	if err != nil {
		return "", err
	}
	// Both bound prefixes have the same length.
	raw, err := boundEncoding.DecodeString(stored[len(OrgBoundPrefix):])
	if err != nil {
		return "", encrypt.ErrDecrypt
	}
	var plain []byte
	switch {
	case IsInstanceBound(stored) && instance == nil:
		return "", ErrNoKey
	case IsInstanceBound(stored):
		plain, err = instance.OpenBytes(raw, scope)
	case orgCipher == nil:
		return "", errNoOrgKey
	default:
		plain, err = orgCipher.OpenBytes(raw, scope)
	}
	return string(plain), err
}

// Sealer seals and opens mailbox credentials for one organization at a time.
type Sealer struct {
	Instance *encrypt.Encrypter
	Orgs     cipher.CipherService
	Mode     Mode
	// Binding is BindingOff when empty.
	Binding Binding
}

// NewSealer builds a Sealer; ModeOrganization requires a cipher service.
func NewSealer(instance *encrypt.Encrypter, orgs cipher.CipherService, mode Mode) (*Sealer, error) {
	if mode == ModeOrganization && orgs == nil {
		return nil, fmt.Errorf("%s=%s needs the organization key service", EnvMode, mode)
	}
	return &Sealer{Instance: instance, Orgs: orgs, Mode: mode}, nil
}

// FromEnv builds the Sealer MAILBOX_CREDENTIALS_SEALING and MAILBOX_CREDENTIALS_BINDING select.
func FromEnv(instance *encrypt.Encrypter, orgs cipher.CipherService) (*Sealer, error) {
	mode, err := ModeFromEnv()
	if err != nil {
		return nil, err
	}
	binding, err := BindingFromEnv()
	if err != nil {
		return nil, err
	}
	s, err := NewSealer(instance, orgs, mode)
	if err != nil {
		return nil, err
	}
	s.Binding = binding
	return s, nil
}

// SealsForOrganizations reports whether new credentials go under organization keys, on disk and to workers.
func (s *Sealer) SealsForOrganizations() bool {
	return s != nil && s.Mode == ModeOrganization && s.Orgs != nil
}

// Reseals reports whether the background reseal has a target: organization keys, or the instance key.
func (s *Sealer) Reseals() bool {
	return s.SealsForOrganizations() || (s != nil && s.Instance != nil)
}

// Cipher resolves an organization's cipher.
func (s *Sealer) Cipher(ctx context.Context, orgID uuid.UUID) (*cipher.Cipher, error) {
	if s == nil || s.Orgs == nil {
		return nil, errors.New("organization key unavailable")
	}
	return s.Orgs.Cipher(ctx, orgID)
}

// targetsOrg reports whether a mailbox's new values go under its organization key.
func (s *Sealer) targetsOrg(orgID *uuid.UUID) bool {
	return s.SealsForOrganizations() && orgID != nil && *orgID != uuid.Nil
}

// Seal seals plain for storage. A mailbox with no organization stays under the instance key.
func (s *Sealer) Seal(ctx context.Context, orgID *uuid.UUID, slot Slot, plain string) (string, error) {
	out, err := s.SealAll(ctx, orgID, slot.Mailbox, []Field{slot.Field}, plain)
	if err != nil {
		return "", err
	}
	return out[0], nil
}

// SealAll seals one mailbox's values, each for the field at its position, with one key lookup.
func (s *Sealer) SealAll(ctx context.Context, orgID *uuid.UUID, mailbox uuid.UUID, fields []Field, plains ...string) ([]string, error) {
	if s == nil {
		return nil, ErrNoKey
	}
	if len(fields) != len(plains) {
		return nil, errors.New("mailbox credentials do not match their fields")
	}
	var c *cipher.Cipher
	if s.targetsOrg(orgID) {
		var err error
		if c, err = s.Orgs.Cipher(ctx, *orgID); err != nil {
			return nil, err
		}
	}
	out := make([]string, len(plains))
	for i, p := range plains {
		var err error
		if out[i], err = s.seal(ctx, c, s.Binding == BindingOn, Slot{mailbox, fields[i]}, p); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// SealWith is Seal for a caller already holding the organization's cipher.
func (s *Sealer) SealWith(ctx context.Context, orgCipher *cipher.Cipher, slot Slot, plain string) (string, error) {
	if s == nil {
		return "", ErrNoKey
	}
	if !s.SealsForOrganizations() {
		orgCipher = nil
	} else if orgCipher == nil {
		return "", errNoOrgKey
	}
	return s.seal(ctx, orgCipher, s.Binding == BindingOn, slot, plain)
}

// seal seals under c, or under the instance key when c is nil.
func (s *Sealer) seal(ctx context.Context, c *cipher.Cipher, bound bool, slot Slot, plain string) (string, error) {
	if c == nil && s.Instance == nil {
		return "", ErrNoKey
	}
	if !bound {
		if c != nil {
			return sealOrg(ctx, c, plain)
		}
		return s.Instance.Encrypt(plain)
	}
	scope, err := slot.scope()
	if err != nil {
		return "", err
	}
	if c != nil {
		raw, err := c.SealBytes([]byte(plain), scope)
		if err != nil {
			return "", err
		}
		return OrgBoundPrefix + boundEncoding.EncodeToString(raw), nil
	}
	if err := checkUnbindable(slot.Field, plain); err != nil {
		return "", err
	}
	raw, err := s.Instance.SealBytes([]byte(plain), scope)
	if err != nil {
		return "", err
	}
	return InstanceBoundPrefix + boundEncoding.EncodeToString(raw), nil
}

// Open returns the plaintext behind a stored value of any format.
func (s *Sealer) Open(ctx context.Context, orgID *uuid.UUID, slot Slot, stored string) (string, error) {
	if s == nil {
		return "", ErrNoKey
	}
	c, err := s.cipherFor(ctx, orgID, stored)
	if err != nil {
		return "", err
	}
	return OpenWith(ctx, c, s.Instance, slot, stored)
}

// cipherFor resolves the organization cipher stored needs, nil when it needs none.
func (s *Sealer) cipherFor(ctx context.Context, orgID *uuid.UUID, stored string) (*cipher.Cipher, error) {
	if !IsOrgSealed(stored) || stored == OrgPrefix {
		return nil, nil
	}
	if orgID == nil || *orgID == uuid.Nil || s.Orgs == nil {
		return nil, errors.New("organization-sealed credential without an organization key")
	}
	return s.Orgs.Cipher(ctx, *orgID)
}

// OpenOrLegacy is Open for columns that predate sealing: a value no key opens is returned verbatim with legacy set.
func (s *Sealer) OpenOrLegacy(ctx context.Context, orgID *uuid.UUID, slot Slot, stored string) (plain string, legacy bool, err error) {
	if s == nil {
		return "", false, ErrNoKey
	}
	c, err := s.cipherFor(ctx, orgID, stored)
	if err != nil {
		return "", false, err
	}
	return s.openOrLegacy(ctx, c, slot, stored)
}

func (s *Sealer) openOrLegacy(ctx context.Context, c *cipher.Cipher, slot Slot, stored string) (plain string, legacy bool, err error) {
	// Every prefixed value is sealed, whichever key it names.
	if strings.HasPrefix(stored, OrgPrefix) {
		plain, err = OpenWith(ctx, c, s.Instance, slot, stored)
		return plain, false, err
	}
	if s.Instance == nil {
		return "", false, ErrNoKey
	}
	if plain, err := s.Instance.Decrypt(stored); err == nil {
		return plain, false, nil
	}
	// Sealed-format values no key opens need their key restored, never a reseal as plaintext.
	if encrypt.LooksSealed(stored) {
		return "", false, encrypt.ErrUnreadable
	}
	legacysecret.Read(legacysecret.MailboxCredential)
	return stored, true, nil
}

// Reseal returns stored in the configured format. It moves a value onto the organization key but never off it,
// and changes its binding only when Binding is on or unbind, or when the key changes. c is the organization's cipher.
// legacyPlaintext allows a column that predates sealing to hold a value in the clear.
func (s *Sealer) Reseal(ctx context.Context, orgID *uuid.UUID, c *cipher.Cipher, slot Slot, stored string, legacyPlaintext bool) (string, bool, error) {
	toOrg := s.targetsOrg(orgID)
	if stored == "" && !toOrg {
		return stored, false, nil
	}
	org, bound := IsOrgSealed(stored), IsBound(stored)
	wantOrg := toOrg || org
	wantBound := s.Binding == BindingOn || (s.Binding != BindingUnbind && bound && wantOrg == org)
	plaintextLeft := legacyPlaintext && !strings.HasPrefix(stored, OrgPrefix) && !encrypt.LooksSealed(stored)
	if wantOrg == org && wantBound == bound && !plaintextLeft {
		return stored, false, nil
	}
	if wantOrg && c == nil {
		return "", false, errNoOrgKey
	}
	if !wantOrg {
		c = nil
	}
	var plain string
	var err error
	switch {
	case stored == "":
		// An empty value is not ciphertext, so there is nothing to open.
	case legacyPlaintext:
		plain, _, err = s.openOrLegacy(ctx, c, slot, stored)
	default:
		plain, err = OpenWith(ctx, c, s.Instance, slot, stored)
	}
	if err != nil {
		return "", false, err
	}
	out, err := s.seal(ctx, c, wantBound, slot, plain)
	if err != nil {
		return "", false, err
	}
	return out, true, nil
}

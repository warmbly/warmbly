package mailcred

import (
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/pkg/encrypt"
)

// Both bound prefixes extend OrgPrefix with a character base64 never holds, so a release
// that predates binding refuses the value instead of reading it as a plaintext token.
const (
	// OrgBoundPrefix marks a value under the organization data key, bound to its mailbox and field.
	OrgBoundPrefix = OrgPrefix + "o."
	// InstanceBoundPrefix marks a value under the instance key, bound to its mailbox and field.
	InstanceBoundPrefix = OrgPrefix + "i."
)

// Binding chooses whether new mailbox credentials are bound to their mailbox and field.
type Binding string

const (
	// BindingOff writes unbound values and leaves bound ones as they are.
	BindingOff Binding = "off"
	// BindingOn writes bound values and binds the stored ones.
	BindingOn Binding = "on"
	// BindingUnbind writes unbound values and unbinds the stored ones, ahead of a rollback.
	BindingUnbind Binding = "unbind"
)

// EnvBinding is the setting that selects the Binding.
const EnvBinding = "MAILBOX_CREDENTIALS_BINDING"

// ParseBinding reads a Binding, treating empty as BindingOff.
func ParseBinding(v string) (Binding, error) {
	switch b := Binding(strings.ToLower(strings.TrimSpace(v))); b {
	case "", BindingOff:
		return BindingOff, nil
	case BindingOn, BindingUnbind:
		return b, nil
	}
	return "", fmt.Errorf("%s must be %q, %q or %q", EnvBinding, BindingOff, BindingOn, BindingUnbind)
}

// BindingFromEnv reads MAILBOX_CREDENTIALS_BINDING.
func BindingFromEnv() (Binding, error) {
	return ParseBinding(os.Getenv(EnvBinding))
}

// Field is the stored column a credential belongs to. The values are part of
// the sealed format, so renaming one makes its bound values unreadable.
type Field string

const (
	FieldSMTPHost     Field = "smtp_host"
	FieldSMTPUser     Field = "smtp_user"
	FieldSMTPPassword Field = "smtp_password"
	FieldIMAPHost     Field = "imap_host"
	FieldIMAPUser     Field = "imap_user"
	FieldIMAPPassword Field = "imap_password"
	FieldAccessToken  Field = "access_token"
	FieldRefreshToken Field = "refresh_token"
)

var (
	// SMTPIMAPFields are the sealed columns of email_accounts_smtp_imap, in the order callers pass them.
	SMTPIMAPFields = []Field{FieldSMTPHost, FieldSMTPUser, FieldSMTPPassword, FieldIMAPHost, FieldIMAPUser, FieldIMAPPassword}
	// OAuthFields are the sealed columns of email_accounts_oauth, in the order callers pass them.
	OAuthFields = []Field{FieldAccessToken, FieldRefreshToken}
)

// Slot is the one place a stored credential is valid: a mailbox and a field of it.
type Slot struct {
	Mailbox uuid.UUID
	Field   Field
}

// scope is the associated data a bound value is authenticated with.
func (s Slot) scope() ([]byte, error) {
	if s.Mailbox == uuid.Nil || s.Field == "" {
		return nil, errors.New("mailbox credential binding needs its mailbox and field")
	}
	return []byte("warmbly:mailbox-credential:v1:" + s.Mailbox.String() + ":" + string(s.Field)), nil
}

// IsBound reports whether a stored value is bound to its mailbox and field, under either key.
func IsBound(stored string) bool {
	return strings.HasPrefix(stored, OrgBoundPrefix) || IsInstanceBound(stored)
}

// IsInstanceBound reports whether a stored value is bound and sealed under the instance key.
func IsInstanceBound(stored string) bool {
	return strings.HasPrefix(stored, InstanceBoundPrefix)
}

// boundEncoding is unpadded so a bound value fits every column its unbound form fits.
var boundEncoding = base64.RawStdEncoding

// maxServerValue is the width of the email_accounts_smtp_imap credential columns.
const maxServerValue = 255

// checkUnbindable refuses a value whose unbound instance form would not fit its column, so unbind always can.
func checkUnbindable(f Field, plain string) error {
	if f == FieldAccessToken || f == FieldRefreshToken || 2*(12+len(plain)+16) <= maxServerValue {
		return nil
	}
	return fmt.Errorf("mailbox credential %s is too long to store", f)
}

// ResealInstanceBound moves a bound value from a read key to the primary instance key, keeping its binding.
func ResealInstanceBound(instance *encrypt.Encrypter, slot Slot, stored string) (string, bool, error) {
	scope, err := slot.scope()
	if err != nil {
		return "", false, err
	}
	raw, err := boundEncoding.DecodeString(strings.TrimPrefix(stored, InstanceBoundPrefix))
	if err != nil {
		return "", false, encrypt.ErrUnreadable
	}
	out, changed, err := instance.ResealBytes(raw, scope)
	if err != nil || !changed {
		return "", false, err
	}
	return InstanceBoundPrefix + boundEncoding.EncodeToString(out), true, nil
}

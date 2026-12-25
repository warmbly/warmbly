package auth

import (
	"time"

	"github.com/warmbly/warmbly/internal/app/appattest"
	"github.com/warmbly/warmbly/internal/models"
)

type AuthData struct {
	Email     string `json:"email"`
	Password  string `json:"password"`
	Turnstile string `json:"turnstile"`
	// AppAttest is the native app's proof, sent instead of Turnstile.
	AppAttest *appattest.Proof `json:"app_attest,omitempty"`
	// Invite is the team-invitation token the signup arrived with. It is what
	// lets an invited person create an account under DISABLE_REGISTRATION=invite_only.
	Invite string `json:"invite"`
	// Acquisition is where the visitor came from, read by the dashboard from
	// the signup URL's query string. Recorded once on the new organization and
	// never updated. Absent for a direct visit, which is most signups.
	Acquisition models.OrgAcquisition `json:"acquisition"`
	// DeviceToken is what LoginConfirm returned when the user asked to
	// remember this browser. Login only: it skips the emailed code.
	DeviceToken string `json:"device_token"`
	// SupportsPasswordChange says the native app can take a password_change_required answer. Login only.
	SupportsPasswordChange bool `json:"supports_password_change,omitempty"`
}

type ConfirmData struct {
	Session   string `json:"session"`
	Code      string `json:"code"`
	Turnstile string `json:"turnstile"`
	// RememberDevice asks for a trusted-device token with the session, so the
	// next sign-in from this browser skips the emailed code. Login only.
	RememberDevice bool `json:"remember_device"`
}

// EmailSignInStart is what POST /auth/email/start takes.
type EmailSignInStart struct {
	Email     string           `json:"email"`
	Turnstile string           `json:"turnstile"`
	AppAttest *appattest.Proof `json:"app_attest,omitempty"`
	// Invite and Acquisition apply only if this ends up creating an account; see AuthData.
	Invite      string                `json:"invite"`
	Acquisition models.OrgAcquisition `json:"acquisition"`
}

// EmailSignInVerify is what POST /auth/email/verify takes: the session from the
// start, and either the emailed code or the secret from the emailed link.
type EmailSignInVerify struct {
	Session string `json:"session"`
	Code    string `json:"code"`
	Secret  string `json:"secret"`
	// Create opens an account when the address has none. Without it the answer is no_account.
	Create bool `json:"create"`
}

// AgentSignInStart is what POST /auth/agent/start takes: the address to email,
// and what the key it leads to is called and may do.
type AgentSignInStart struct {
	Email string `json:"email"`
	models.CLIAuthStartRequest
}

// AgentSignInVerify is what POST /auth/agent/verify takes: both secrets the
// start returned, and the code its owner read from their email.
type AgentSignInVerify struct {
	Session    string `json:"session"`
	DeviceCode string `json:"device_code"`
	Code       string `json:"code"`
}

type ResetPasswordStart struct {
	Email     string           `json:"email"`
	Turnstile string           `json:"turnstile"`
	AppAttest *appattest.Proof `json:"app_attest,omitempty"`
}

type ResetPasswordConfirm struct {
	// Session is the reset session POST /auth/reset-password/session returned,
	// or the emailed link token itself from a client that predates that step.
	Session  string `json:"session"`
	Password string `json:"password"`
	// RevokeAPICredentials also ends the user's app authorizations and the API keys they created.
	RevokeAPICredentials bool             `json:"revoke_api_credentials,omitempty"`
	Turnstile            string           `json:"turnstile"`
	AppAttest            *appattest.Proof `json:"app_attest,omitempty"`
}

// ResetPasswordExchange is the emailed link token, presented in a body so the
// reset session it opens never travels in a URL.
type ResetPasswordExchange struct {
	Token string `json:"token"`
}

// ResetPasswordSession is the reset session a link opens, for the confirm step.
type ResetPasswordSession struct {
	Session   string    `json:"session"`
	ExpiresAt time.Time `json:"expires_at"`
}

type ChangePassword struct {
	CurrentPassword string `json:"current_password"`
	NewPassword     string `json:"new_password"`
	// RevokeAPICredentials also ends the user's app authorizations and the API keys they created.
	RevokeAPICredentials bool `json:"revoke_api_credentials,omitempty"`
}

// SSOLinkData is what POST /auth/sso/link takes: the challenge a federated
// sign-in came back with, and the password of the account it resolved to.
type SSOLinkData struct {
	PendingToken string `json:"pending_token"`
	Password     string `json:"password"`
}

// InitialPasswordData is what POST /auth/login/initial-password takes: the
// challenge a password_change_required sign-in returned and the new password.
type InitialPasswordData struct {
	PendingToken string `json:"pending_token"`
	Password     string `json:"password"`
	// DeviceToken is the remembered-browser token LoginStart takes, for the emailed-code step that follows.
	DeviceToken string `json:"device_token"`
}

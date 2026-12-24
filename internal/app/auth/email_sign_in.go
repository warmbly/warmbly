package auth

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"net/mail"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/redis/go-redis/v9"
	"github.com/warmbly/warmbly/internal/app/appattest"
	"github.com/warmbly/warmbly/internal/app/token"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/notify/templates"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/argon2"
	"github.com/warmbly/warmbly/internal/pkg/crypt"
)

// ErrEmailSignInDisabled refuses email sign-in where the deployment has it off
// or cannot deliver mail.
var ErrEmailSignInDisabled = errx.NewWithIdentifier(errx.Forbidden, "email_sign_in_disabled",
	"Signing in by email is turned off on this server. Use another sign-in method.")

// ErrNoAccount answers a proven address that has no account, so the person
// decides whether to create one. Only the address's owner can see it.
var ErrNoAccount = errx.NewWithIdentifier(errx.NotFound, "no_account",
	"No account uses this email address yet.")

func getEmailSignInKey(sessionID uuid.UUID) string {
	return "email_sign_in:" + sessionID.String()
}

// getEmailSignInFailureKey counts wrong codes for one address across sessions.
func getEmailSignInFailureKey(email string) string {
	return "email_sign_in_fail:" + crypt.SHA256(email)
}

// EmailSignInStart emails a link and a code. It answers every address the same
// way: whether an account exists is only looked up once the address is proven.
func (s *authService) EmailSignInStart(ctx context.Context, data *EmailSignInStart, ipaddr string) (*models.EmailSignInSession, *errx.Error) {
	if !s.policy.EmailSignIn || (!s.mailDelivers && !s.policy.ShowCodes) {
		return nil, ErrEmailSignInDisabled
	}
	if xerr := s.verifyHuman(ctx, appattest.ActionEmailSignIn, data.Turnstile, data.AppAttest, ipaddr); xerr != nil {
		return nil, xerr
	}

	address := normalizeEmail(data.Email)
	if parsed, err := mail.ParseAddress(address); err != nil || parsed.Address != address || models.InternalAddress(address) {
		return nil, errx.ErrEmail
	}
	if xerr := s.canSendEmail(ctx, emailFlowEmailSignIn, address); xerr != nil {
		return nil, xerr
	}

	nonce, err := crypt.Nonce()
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	secret, err := crypt.Nonce()
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	code, err := crypt.VerificationCode()
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	codeHash, err := argon2.Hash(code)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}

	issuedAt := time.Now()
	expiresAt := issuedAt.Add(AuthSessionTTL)
	sessionID := uuid.New()

	pending := &models.EmailSignInPending{
		CodeHash: codeHash,
		LinkHash: crypt.SHA256(secret),
		Nonce:    nonce,
		Invite:   data.Invite,
	}
	if acq := data.Acquisition.Normalize(); !acq.Empty() {
		pending.Acquisition = &acq
	}
	if xerr := s.saveEmailSignIn(ctx, sessionID, pending, time.Until(expiresAt)); xerr != nil {
		return nil, xerr
	}

	sessionToken, err := s.tokenService.GenerateTokenFor(token.PurposeEmailSignIn, uuid.Nil, sessionID, address, nonce, issuedAt, expiresAt)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}

	// The link only opens in the browser that asked, so the native app gets the code alone.
	link := ""
	if data.AppAttest == nil {
		link = config.GetEmailSignInURL(sessionID.String(), secret, config.DashboardOriginFromContext(ctx))
	}
	html, err := templates.GenerateEmailSignInHTML(code, link, AuthSessionTTL)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	// Reported by the transport; see LoginStart.
	if err := s.sendCodeEmail(ctx, address, code, html); err != nil {
		return nil, errx.ErrMailUndeliverable
	}

	return &models.EmailSignInSession{
		ID: sessionID, Session: sessionToken, ExpiresAt: expiresAt,
		DevCode: s.devOnly(code), DevLink: s.devOnly(link),
	}, nil
}

// EmailSignInVerify takes the code or the link's secret together with the
// session the start returned, and signs the address's owner in.
func (s *authService) EmailSignInVerify(ctx context.Context, data *EmailSignInVerify, origin SignupOrigin) (*models.EmailSignInResult, *errx.Error) {
	if !s.policy.EmailSignIn {
		return nil, ErrEmailSignInDisabled
	}
	claims, xerr := s.tokenService.VerifyTokenFor(token.PurposeEmailSignIn, data.Session)
	if xerr != nil {
		return nil, xerr
	}
	pending, xerr := s.getEmailSignIn(ctx, claims.SessionID)
	if xerr != nil {
		return nil, xerr
	}
	if pending == nil || pending.Nonce != claims.Nonce {
		return nil, errx.ErrSession
	}

	sessKey := getEmailSignInKey(claims.SessionID)
	address := claims.Email
	if data.Secret != "" {
		// 128 random bits, so a miss is not a guess worth charging.
		if subtle.ConstantTimeCompare([]byte(crypt.SHA256(data.Secret)), []byte(pending.LinkHash)) != 1 {
			return nil, errx.ErrSession
		}
	} else if xerr := s.checkEmailSignInCode(ctx, sessKey, address, data.Code, pending.CodeHash, time.Until(claims.ExpiresAt.Time)); xerr != nil {
		return nil, xerr
	}

	user, uerr := s.userRepository.GetUserByEmail(ctx, address)
	if uerr != nil && !errors.Is(uerr, errx.ErrUser) {
		errs.CaptureException(uerr)
		return nil, errx.InternalError()
	}
	if uerr != nil {
		return s.emailSignInCreate(ctx, sessKey, address, data.Create, pending, origin)
	}

	// An issued initial password is replaced through the password sign-in, never bypassed here.
	issued, xerr := s.authRepository.InitialPasswordPending(ctx, user.ID)
	if xerr != nil {
		return nil, xerr
	}
	if issued {
		return nil, errx.ErrPasswordChangeRequired
	}
	if !s.consumeCodeSession(ctx, sessKey) {
		return nil, errx.ErrSession
	}
	result, xerr := s.finishLoginAs(ctx, user.ID, origin.IP, origin.UserAgent, token.AuthProviderEmail)
	if xerr != nil {
		return nil, xerr
	}
	return &models.EmailSignInResult{AuthSession: models.AuthSession{
		Token:         result.Token,
		TwoFARequired: result.TwoFARequired,
		PendingToken:  result.PendingToken,
		ExpiresIn:     result.ExpiresIn,
	}}, nil
}

// checkEmailSignInCode charges the session and the address before the code is
// compared. The code is this sign-in's only secret, so the address carries its
// own budget: a fresh session never buys fresh guesses.
func (s *authService) checkEmailSignInCode(ctx context.Context, sessKey, address, code, codeHash string, ttl time.Duration) *errx.Error {
	failKey := getEmailSignInFailureKey(address)
	if ok, xerr := s.reserveAttempt(ctx, sessKey+":tries", EmailSignInAttempts, ttl); xerr != nil {
		return xerr
	} else if !ok {
		return errx.ErrCodeLimit
	}
	if ok, xerr := s.reserveAttempt(ctx, failKey, EmailSignInFailureLimit, EmailSignInFailureTTL); xerr != nil {
		return xerr
	} else if !ok {
		return errx.ErrCodeLimit
	}

	match, err := argon2.Verify(strings.Join(strings.Fields(code), ""), codeHash)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}
	if !match {
		return errx.ErrCode
	}
	// A right code costs nothing, so the same one can still confirm creating the account.
	s.releaseAttempt(ctx, sessKey+":tries")
	s.releaseAttempt(ctx, failKey)
	return nil
}

// emailSignInCreate opens an account for a proven address nobody has, under the
// same signup policy as registration. The session survives a refusal.
func (s *authService) emailSignInCreate(ctx context.Context, sessKey, address string, create bool, pending *models.EmailSignInPending, origin SignupOrigin) (*models.EmailSignInResult, *errx.Error) {
	if xerr := s.signupAllowed(ctx, address, pending.Invite); xerr != nil {
		return nil, xerr
	}
	if xerr := s.portalSignupAllowed(ctx, address, pending.Invite); xerr != nil {
		return nil, xerr
	}
	if !create {
		return nil, ErrNoAccount
	}
	if !s.consumeCodeSession(ctx, sessKey) {
		return nil, errx.ErrSession
	}

	attr := SignupAttribution{Invite: pending.Invite}
	if pending.Acquisition != nil {
		attr.Acquisition = *pending.Acquisition
	}
	// No password: the account signs in by email until its owner sets one.
	u, xerr := s.createAccount(ctx, address, "", attr, origin)
	if xerr != nil {
		return nil, xerr
	}
	session, xerr := s.sessionForNewAccount(ctx, u, origin)
	if xerr != nil {
		return nil, xerr
	}
	return &models.EmailSignInResult{AuthSession: *session, Created: true}, nil
}

func (s *authService) saveEmailSignIn(ctx context.Context, sessionID uuid.UUID, pending *models.EmailSignInPending, ttl time.Duration) *errx.Error {
	data, err := json.Marshal(pending)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}
	if err := s.cache.Set(ctx, getEmailSignInKey(sessionID), data, ttl).Err(); err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}
	return nil
}

func (s *authService) getEmailSignIn(ctx context.Context, sessionID uuid.UUID) (*models.EmailSignInPending, *errx.Error) {
	data, err := s.cache.Get(ctx, getEmailSignInKey(sessionID)).Bytes()
	if err != nil {
		if errors.Is(err, redis.Nil) {
			return nil, nil
		}
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	var pending models.EmailSignInPending
	if err := json.Unmarshal(data, &pending); err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	return &pending, nil
}

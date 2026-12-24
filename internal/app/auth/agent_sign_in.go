package auth

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"net/mail"
	"time"

	"github.com/google/uuid"
	"github.com/redis/go-redis/v9"

	"github.com/warmbly/warmbly/internal/app/token"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/notify/templates"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/argon2"
	"github.com/warmbly/warmbly/internal/pkg/climit"
	"github.com/warmbly/warmbly/internal/pkg/crypt"
)

var (
	// ErrAgentSignInLimit sends the agent to the browser approval, which has its own budget.
	ErrAgentSignInLimit = errx.NewWithIdentifier(errx.TooManyRequests, "agent_sign_in_limit",
		"Too many emailed agent sign-ins. Use the browser approval instead, or try again later.")
	// ErrAgentCode is a wrong code, named so an agent can ask for it again instead of starting over.
	ErrAgentCode = errx.NewWithIdentifier(errx.BadRequest, "agent_code_invalid",
		"That code is not right. Check it with the person who received it and try again.")
	// ErrAgentScopes answers a request made only of scopes an emailed code cannot give.
	ErrAgentScopes = errx.NewWithIdentifier(errx.BadRequest, "agent_scopes_unavailable",
		"An emailed code cannot give any of the scopes requested. Ask for them through the browser approval.")
	// ErrAgentApprovalRequired is what an address that already has an account gets: its owner approves in the browser.
	ErrAgentApprovalRequired = errx.NewWithIdentifier(errx.Conflict, "agent_approval_required",
		"This address already has an account, so its owner approves this in the browser. Send them verification_uri_complete and keep polling.")
)

// AgentHandshakes is the browser-approved key handshake an agent sign-in rides
// on. Satisfied by cliauth.Service.
type AgentHandshakes interface {
	StartCode(ctx context.Context, req models.CLIAuthStartRequest) (*models.CLIAuthStartResponse, *errx.Error)
	DescribeCode(ctx context.Context, userCode string) (*models.CLIAuthCode, *errx.Error)
	ApproveCode(ctx context.Context, userCode string, orgID, userID uuid.UUID, limit uint64) (*models.CLIAuthCode, *errx.Error)
	PollCode(ctx context.Context, deviceCode string) (*models.CLIAuthPollResponse, *errx.Error)
}

func (s *authService) WireAgentHandshakes(h AgentHandshakes) { s.agentHandshakes = h }

func getAgentSignInKey(sessionID uuid.UUID) string { return "agent_sign_in:" + sessionID.String() }

// AgentSignInStart opens a handshake and emails a code. Either one finishes it:
// the code opens a new account, the approval link connects an existing one.
//
// An agent cannot solve a captcha, so its place is taken by the limits here and
// on the route, and all of them refuse when the cache cannot count.
func (s *authService) AgentSignInStart(ctx context.Context, data *AgentSignInStart) (*models.AgentSignInSession, *errx.Error) {
	if !s.policy.EmailSignIn || (!s.mailDelivers && !s.policy.ShowCodes) || s.agentHandshakes == nil {
		return nil, ErrEmailSignInDisabled
	}
	address := normalizeEmail(data.Email)
	if parsed, err := mail.ParseAddress(address); err != nil || parsed.Address != address || models.InternalAddress(address) {
		return nil, errx.ErrEmail
	}
	if data.Scopes == 0 {
		data.Scopes = models.AgentSignInScopes
	}
	// The approval link carries everything asked for; the code gives only the agent set, so it needs some of it.
	if data.Scopes&models.AgentSignInScopes == 0 {
		return nil, ErrAgentScopes
	}
	if xerr := s.agentSignInBudget(ctx, "agent_sign_in_to:"+crypt.SHA256(address), AgentSignInAddressLimit, AgentSignInAddressTTL); xerr != nil {
		return nil, xerr
	}
	if xerr := s.agentSignInBudget(ctx, "agent_sign_in_all", AgentSignInInstanceLimit, AgentSignInInstanceTTL); xerr != nil {
		return nil, xerr
	}

	nonce, err := crypt.Nonce()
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

	if data.ClientName == "" {
		data.ClientName = "AI agent"
	}
	handshake, xerr := s.agentHandshakes.StartCode(ctx, data.CLIAuthStartRequest)
	if xerr != nil {
		return nil, xerr
	}

	issuedAt := time.Now()
	expiresAt := issuedAt.Add(AuthSessionTTL)
	sessionID := uuid.New()
	pending, err := json.Marshal(&models.AgentSignInPending{
		CodeHash:   codeHash,
		Nonce:      nonce,
		UserCode:   handshake.UserCode,
		DeviceHash: crypt.SHA256(handshake.DeviceCode),
	})
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	if err := s.cache.Set(ctx, getAgentSignInKey(sessionID), pending, AuthSessionTTL).Err(); err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	sessionToken, err := s.tokenService.GenerateTokenFor(token.PurposeAgentSignIn, uuid.Nil, sessionID, address, nonce, issuedAt, expiresAt)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}

	html, err := templates.GenerateAgentCodeHTML(code, AuthSessionTTL)
	if err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	if err := s.sendCodeEmail(ctx, address, code, html); err != nil {
		return nil, errx.ErrMailUndeliverable
	}
	return &models.AgentSignInSession{
		CLIAuthStartResponse: *handshake,
		Session:              sessionToken, ExpiresAt: expiresAt, DevCode: s.devOnly(code),
	}, nil
}

// AgentSignInVerify takes the emailed code and answers with the key of the
// account it opened. A code never connects an account that already exists.
func (s *authService) AgentSignInVerify(ctx context.Context, data *AgentSignInVerify, origin SignupOrigin) (*models.AgentSignInResult, *errx.Error) {
	if !s.policy.EmailSignIn || s.agentHandshakes == nil {
		return nil, ErrEmailSignInDisabled
	}
	claims, xerr := s.tokenService.VerifyTokenFor(token.PurposeAgentSignIn, data.Session)
	if xerr != nil {
		return nil, xerr
	}
	pending, xerr := s.getAgentSignIn(ctx, claims.SessionID)
	if xerr != nil {
		return nil, xerr
	}
	if pending == nil || pending.Nonce != claims.Nonce ||
		subtle.ConstantTimeCompare([]byte(crypt.SHA256(data.DeviceCode)), []byte(pending.DeviceHash)) != 1 {
		return nil, errx.ErrSession
	}

	sessKey := getAgentSignInKey(claims.SessionID)
	address := claims.Email
	if xerr := s.checkEmailedCode(ctx, sessKey, "agent_sign_in_fail:"+crypt.SHA256(address), data.Code, pending.CodeHash, time.Until(claims.ExpiresAt.Time)); xerr == errx.ErrCode {
		return nil, ErrAgentCode
	} else if xerr != nil {
		return nil, xerr
	}

	_, uerr := s.userRepository.GetUserByEmail(ctx, address)
	if uerr == nil {
		return nil, ErrAgentApprovalRequired
	}
	if !errors.Is(uerr, errx.ErrUser) {
		errs.CaptureException(uerr)
		return nil, errx.InternalError()
	}
	if xerr := s.signupAllowed(ctx, address, ""); xerr != nil {
		return nil, xerr
	}
	if xerr := s.portalSignupAllowed(ctx, address, ""); xerr != nil {
		return nil, xerr
	}
	// A handshake already declined or approved in the browser opens nothing here; the poll reports it.
	handshake, xerr := s.agentHandshakes.DescribeCode(ctx, pending.UserCode)
	if xerr != nil {
		return nil, xerr
	}
	if handshake.Status != models.CLIAuthCodePending {
		return nil, ErrAgentApprovalRequired
	}
	if !s.consumeCodeSession(ctx, sessKey) {
		return nil, errx.ErrSession
	}

	user, xerr := s.createAccount(ctx, address, "", SignupAttribution{
		Acquisition: models.OrgAcquisition{UTMSource: "agent"},
	}, origin)
	if xerr == errx.ErrAccountExists {
		return nil, ErrAgentApprovalRequired
	}
	if xerr != nil {
		return nil, xerr
	}

	// The account exists from here on, so a failure below falls back to the browser approval.
	keyCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), newAccountSignInTimeout)
	defer cancel()
	org, xerr := s.organizationService.GetUserDefaultOrganization(keyCtx, user.ID)
	if xerr != nil || org == nil {
		return nil, ErrAgentApprovalRequired
	}
	// No one signed in to approve this, so the key stays inside the agent set whatever was asked for.
	approved, xerr := s.agentHandshakes.ApproveCode(keyCtx, pending.UserCode, org.ID, user.ID, models.AgentSignInScopes)
	if xerr != nil {
		errs.CaptureException(xerr)
		return nil, ErrAgentApprovalRequired
	}
	key, xerr := s.agentHandshakes.PollCode(keyCtx, data.DeviceCode)
	if xerr != nil {
		errs.CaptureException(xerr)
		return nil, ErrAgentApprovalRequired
	}
	// Known here, so the answer and its audit record never depend on the poll's lookup.
	key.UserID, key.OrganizationID, key.APIKeyID = &user.ID, &org.ID, approved.APIKeyID
	return &models.AgentSignInResult{CLIAuthPollResponse: *key, Created: true}, nil
}

func (s *authService) agentSignInBudget(ctx context.Context, key string, limit int64, window time.Duration) *errx.Error {
	count, err := climit.Limit(ctx, s.cache, key, window)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}
	if count > limit {
		return ErrAgentSignInLimit
	}
	return nil
}

func (s *authService) getAgentSignIn(ctx context.Context, sessionID uuid.UUID) (*models.AgentSignInPending, *errx.Error) {
	data, err := s.cache.Get(ctx, getAgentSignInKey(sessionID)).Bytes()
	if err != nil {
		if errors.Is(err, redis.Nil) {
			return nil, nil
		}
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	var pending models.AgentSignInPending
	if err := json.Unmarshal(data, &pending); err != nil {
		errs.CaptureException(err)
		return nil, errx.InternalError()
	}
	return &pending, nil
}

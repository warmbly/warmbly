package auth

import (
	"context"
	"errors"
	"net/mail"
	"strings"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/observability/errs"

	"github.com/warmbly/warmbly/internal/app/orgrisk"
	"github.com/warmbly/warmbly/internal/app/partners"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/analytics"
	"github.com/warmbly/warmbly/internal/pkg/displayname"
	"github.com/warmbly/warmbly/internal/pkg/signuprisk"
	"github.com/warmbly/warmbly/internal/repository"
)

// createAccount provisions a user, their organization and their trial. Both
// registration paths share it: the emailed-code confirm, and the direct create
// used when email verification is off.
//
// invite, when it resolves, puts the account straight into the inviting
// organization instead of a fresh empty one.
// SignupOrigin is where a signup came from. Captured so accounts opened by one
// actor can be correlated later; RegistrationStart used to take the address
// only for the CAPTCHA check and then drop it.
type SignupOrigin struct {
	IP        string
	UserAgent string
}

// SignupAttribution is everything the signup link carried: the team invitation
// it may hold and where the person came from. Both are captured at
// RegistrationStart, held on the registration session across the emailed
// code, and applied once the account and its organization exist.
type SignupAttribution struct {
	Invite      string
	Acquisition models.OrgAcquisition
}

func (s *authService) createAccount(ctx context.Context, address, passwordHash string, attr SignupAttribution, origin SignupOrigin) (*models.User, *errx.Error) {
	email, perr := mail.ParseAddress(address)
	if perr != nil {
		return nil, errx.ErrEmail
	}
	// The single write path for a new account, so the stored form is decided
	// here even though every caller already folded it.
	email.Address = normalizeEmail(email.Address)

	// Whether the invitation is the only thing that permitted this signup.
	// When it is, a failed accept cannot fall through to a personal workspace:
	// that would turn an invite-gated signup into an unrelated account.
	inviteRequired := s.inviteIsLoadBearing(ctx, attr.Invite)

	var u *models.User
	var member *models.OrganizationMember
	if attr.Invite != "" && s.organizationService != nil {
		var xerr *errx.Error
		u, member, xerr = s.organizationService.CreateInvitedUser(ctx, attr.Invite, email, passwordHash)
		if xerr != nil && (inviteRequired || xerr != errx.ErrInvitationInvalid) {
			return nil, xerr
		}
	} else if inviteRequired {
		return nil, errx.ErrInvitationInvalid
	}
	if u == nil {
		var xerr error
		u, xerr = s.userRepository.CreateUser(ctx, email, passwordHash)
		if xerr != nil {
			if errors.Is(xerr, repository.ErrUserEmailTaken) {
				return nil, errx.ErrAccountExists
			}
			errs.CaptureException(xerr)
			return nil, errx.InternalError()
		}
	}

	// Only a cached copy: the account is stored, and the next read loads it from there.
	if err := s.userService.SaveUser(ctx, u); err != nil {
		errs.CaptureException(err)
	}

	s.recordSignupOrigin(ctx, u.ID, u.Email, origin)

	// An invited signup needs neither a personal workspace nor its own trial.
	if member != nil {
		s.notifyOperatorSignup(u, "")
		var joined *models.Organization
		if org, oerr := s.organizationService.Get(ctx, member.OrganizationID); oerr == nil {
			joined = org
		}
		s.countSignup(u, joined, attr, origin)
		return u, nil
	}

	org := s.signupWorkspace(ctx, u, attr.Acquisition)

	// Fold the signup's own risk into the new workspace's posture. A signup
	// signal alone can only ever reach `watch`, which by definition changes
	// nothing a customer can feel; it takes several detectors agreeing to
	// restrict anything.
	if org != nil {
		s.recordSignupRisk(ctx, org.ID, u.Email, origin)
	}

	// Start 2-week free trial for new user (linked to organization)
	if s.trialService != nil && org != nil {
		if err := s.trialService.StartFreeTrialWithOrg(ctx, u.ID, org.ID); err != nil {
			errs.CaptureException(err)
			// Don't fail registration if trial creation fails
		} else if s.productAnalytics != nil {
			// Counted here rather than in the browser because this is where
			// the trial actually starts; a self-host with billing off never
			// reaches this line and so never reports one.
			s.productAnalytics.Capture("trial_started", s.analyticsRequest(u, org, origin), nil)
		}
	}

	workspace := ""
	if org != nil {
		workspace = org.Name
	}
	s.notifyOperatorSignup(u, workspace)
	s.countSignup(u, org, attr, origin)

	return u, nil
}

func (s *authService) signupWorkspace(ctx context.Context, u *models.User, acq models.OrgAcquisition) *models.Organization {
	if s.organizationService == nil {
		return nil
	}
	name := displayname.DefaultWorkspace(u.FirstName)
	var click string
	if s.partners != nil {
		click = s.partners.SignupClick(acq.PartnerClickID)
	}
	var org *models.Organization
	var xerr *errx.Error
	if click != "" {
		org, xerr = s.organizationService.CreateReferred(ctx, u.ID, name, click)
	} else {
		org, xerr = s.organizationService.Create(ctx, u.ID, name, "")
	}
	if xerr != nil {
		errs.CaptureException(xerr)
		return nil
	}
	s.attributeWorkspace(ctx, u, org, acq)
	return org
}

// The workspace already owns the referral. Channel analytics and immediate reporting are best effort.
func (s *authService) attributeWorkspace(ctx context.Context, u *models.User, org *models.Organization, acq models.OrgAcquisition) {
	if org == nil {
		return
	}
	acq = acq.Normalize()
	acq.OrganizationID = org.ID
	if channel := acq.Channel(); s.acquisition != nil && !channel.Empty() {
		if err := s.acquisition.RecordOrganizationAcquisition(ctx, &channel); err != nil {
			errs.CaptureException(err)
		}
	}
	if s.partners != nil && acq.PartnerClickID != "" && u != nil {
		s.partners.RecordSignup(ctx, org.ID, acq.PartnerClickID, partners.Customer{
			Email: u.Email,
			Name:  displayname.FullName(u.FirstName, u.LastName),
		})
	}
}

// analyticsRequest names the new account and workspace on a server-side
// event, under the same user id the dashboard identifies the browser with,
// so the signup and the session that led to it are one person in PostHog.
// The request's address and user agent ride along so the event is geolocated
// and attributed to the right device.
func (s *authService) analyticsRequest(u *models.User, org *models.Organization, origin SignupOrigin) analytics.Request {
	req := analytics.Request{
		IP:        origin.IP,
		UserAgent: origin.UserAgent,
		Host:      s.analyticsHost,
	}
	if u != nil {
		req.UserID = u.ID.String()
		req.Email = u.Email
		req.Name = strings.TrimSpace(u.FirstName + " " + u.LastName)
	}
	if org != nil {
		req.OrganizationID = org.ID.String()
		req.OrganizationName = org.Name
	}
	return req
}

// countSignup records the finished signup in product analytics. The channel
// it came from goes on the event and, write-once, on the person: where
// somebody came from does not change later, and it is what a funnel from the
// marketing site to a paying workspace is built on.
func (s *authService) countSignup(u *models.User, org *models.Organization, attr SignupAttribution, origin SignupOrigin) {
	if s.productAnalytics == nil {
		return
	}
	acq := attr.Acquisition.Normalize()
	channel := map[string]any{}
	if acq.UTMSource != "" {
		channel["utm_source"] = acq.UTMSource
	}
	if acq.UTMMedium != "" {
		channel["utm_medium"] = acq.UTMMedium
	}
	if acq.UTMCampaign != "" {
		channel["utm_campaign"] = acq.UTMCampaign
	}
	if acq.LandingPath != "" {
		channel["landing_path"] = acq.LandingPath
	}
	if acq.ReferrerHost != "" {
		channel["referrer_host"] = acq.ReferrerHost
	}
	props := map[string]any{
		"invited": attr.Invite != "",
	}
	for k, v := range channel {
		props[k] = v
	}

	req := s.analyticsRequest(u, org, origin)
	if len(channel) > 0 {
		req.SetOnce = channel
	}
	s.productAnalytics.Capture("signup_completed", req, props)
}

// notifyOperatorSignup raises the operator alert for a finished signup. Both
// the invited and the self-serve path go through it so neither can be missed.
func (s *authService) notifyOperatorSignup(u *models.User, workspace string) {
	if s.opsNotify == nil || u == nil {
		return
	}
	s.opsNotify.NotifyOperator(
		"user.registered",
		"New signup: "+u.Email,
		"A new account finished signing up.",
		map[string]string{
			"Email":     u.Email,
			"Name":      displayname.FullName(u.FirstName, u.LastName),
			"Workspace": workspace,
		},
	)
}

// signupAllowed enforces DISABLE_REGISTRATION.
//
// The first-launch exemption is what makes invite_only safe as a default: an
// instance with no users yet always accepts the first signup, so there is no
// chicken-and-egg where the lockdown blocks the account that would issue the
// invitations. Plausible's MaybeDisableRegistration plug works the same way.
//
// invite holds the invitation token the caller signed up with, if any. Without
// it invite_only would be indistinguishable from fully closed, because
// accepting an invitation requires an account and the invitation is what would
// create one.
func (s *authService) signupAllowed(ctx context.Context, address, invite string) *errx.Error {
	if s.policy.PublicSignupsAllowed() {
		return nil
	}

	// The exemption exists so invite_only cannot deadlock a fresh install with
	// nobody to issue the first invitation. An operator who asked for `true`
	// asked for closed, and the setup link plus warmblyctl already cover the
	// first account, so the exemption does not extend to them.
	if s.policy.Registration != config.RegistrationClosed {
		empty, err := s.userRepository.IsEmpty(ctx)
		if err != nil {
			errs.CaptureException(err)
			return errx.InternalError()
		}
		if empty {
			return nil
		}
	}

	if s.policy.Registration == config.RegistrationInviteOnly {
		// The operator can require that an admin creates the account instead,
		// so the invitation stops being a self-service signup capability. With
		// it off nobody can self-register, which is what closed reports.
		if !s.invitedSignupAllowed(ctx) {
			return errx.ErrRegistrationClosed
		}
		if invite == "" {
			return errx.ErrRegistrationInviteOnly
		}
		if s.inviteAllows(ctx, invite, address) {
			return nil
		}
		return errx.ErrInvitationInvalid
	}

	return errx.ErrRegistrationClosed
}

// ErrPortalRegistrationClosed refuses a signup sent from an agency portal that carries no invitation.
var ErrPortalRegistrationClosed = errx.NewWithIdentifier(errx.Forbidden, "portal_registration_closed",
	"Accounts on an agency portal are set up from an invitation. Open the link in the invitation you received.")

// portalSignupAllowed holds a signup sent from a verified portal origin to a live invitation for this address.
func (s *authService) portalSignupAllowed(ctx context.Context, address, invite string) *errx.Error {
	if config.PortalOrigin(config.DashboardOriginFromContext(ctx)) == "" {
		return nil
	}
	if invite == "" {
		return ErrPortalRegistrationClosed
	}
	if !s.inviteAllows(ctx, invite, address) {
		return errx.ErrInvitationInvalid
	}
	return nil
}

// invitedSignupAllowed reports whether an invitee may create their own account.
// Defaults to true, so an unwired settings service keeps the invite flow working.
func (s *authService) invitedSignupAllowed(ctx context.Context) bool {
	if s.settings == nil {
		return true
	}
	return s.settings.AllowInvitedSignup(ctx)
}

// inviteIsLoadBearing reports whether the invitation is the only reason this
// signup was permitted. Open registration and the first-launch exemption both
// stand on their own, so a failed accept may fall through to a personal org.
func (s *authService) inviteIsLoadBearing(ctx context.Context, invite string) bool {
	if invite == "" || s.policy == nil || s.policy.Registration != config.RegistrationInviteOnly {
		return false
	}
	if empty, err := s.userRepository.IsEmpty(ctx); err == nil && empty {
		return false
	}
	return true
}

// inviteAllows reports whether a live invitation for this exact address backs
// the signup. The token is the capability, so this is not an enumeration
// oracle: a caller without one learns nothing.
func (s *authService) inviteAllows(ctx context.Context, invite, address string) bool {
	if s.organizationService == nil {
		return false
	}
	preview, err := s.organizationService.PreviewInvitation(ctx, invite)
	if err != nil || preview == nil || preview.Expired {
		return false
	}
	return strings.EqualFold(strings.TrimSpace(preview.Email), strings.TrimSpace(address))
}

// federatedSignupAllowed gates just-in-time provisioning from an identity
// provider. The address is already verified by the IdP, so an invitation is
// matched by address rather than by token here.
//
// SSO_AUTO_PROVISION is the explicit opt-out for operators whose position is
// "my IdP is the gate": Grafana's per-provider allow_sign_up and Miniflux's
// OAUTH2_USER_CREATION are the same switch.
func (s *authService) federatedSignupAllowed(ctx context.Context, address string) *errx.Error {
	if s.policy.SSOAutoProvision || s.policy.PublicSignupsAllowed() {
		return nil
	}

	if s.policy.Registration != config.RegistrationClosed {
		empty, err := s.userRepository.IsEmpty(ctx)
		if err != nil {
			errs.CaptureException(err)
			return errx.InternalError()
		}
		if empty {
			return nil
		}
	}

	if s.policy.Registration == config.RegistrationInviteOnly {
		// Same knob as the password path: an operator can require that an
		// admin creates the account rather than the invitee signing in first.
		if !s.invitedSignupAllowed(ctx) {
			return errx.ErrRegistrationClosed
		}
		if s.hasPendingInvitation(ctx, address) {
			return nil
		}
		return errx.ErrRegistrationInviteOnly
	}

	return errx.ErrRegistrationClosed
}

// hasPendingInvitation reports whether a live invitation is waiting for this
// address. Only ever called with an address the IdP asserted, so it answers
// nothing for an anonymous caller.
func (s *authService) hasPendingInvitation(ctx context.Context, address string) bool {
	if s.organizationService == nil {
		return false
	}
	invitations, err := s.organizationService.GetUserPendingInvitations(ctx, address)
	if err != nil {
		return false
	}
	for i := range invitations {
		if !invitations[i].IsExpired() {
			return true
		}
	}
	return false
}

// acceptPendingInvitation redeems the first live invitation waiting for this
// address, so a federated signup lands in the inviting organization instead of
// leaving the invitation pending. Reported, so the caller knows whether the
// personal-workspace fallback is still needed.
func (s *authService) acceptPendingInvitation(ctx context.Context, userID uuid.UUID, address string) bool {
	if s.organizationService == nil {
		return false
	}
	invitations, err := s.organizationService.GetUserPendingInvitations(ctx, address)
	if err != nil {
		return false
	}
	for i := range invitations {
		if invitations[i].IsExpired() {
			continue
		}
		if _, aerr := s.organizationService.AcceptInvitationByID(ctx, invitations[i].ID, userID, address); aerr == nil {
			return true
		}
	}
	return false
}

// RegistrationMode reports the effective mode for the /auth/config endpoint,
// resolving the first-launch exemption so the login screen can show a signup
// form on a brand new instance.
func (s *authService) RegistrationMode(ctx context.Context) string {
	if s.policy.PublicSignupsAllowed() {
		return config.RegistrationOpen
	}
	if empty, err := s.userRepository.IsEmpty(ctx); err == nil && empty {
		return config.RegistrationOpen
	}
	// With invited self-signup turned off, invite_only accepts nobody, so
	// reporting it would render a signup form that always refuses.
	if s.policy.Registration == config.RegistrationInviteOnly && !s.invitedSignupAllowed(ctx) {
		return config.RegistrationClosed
	}
	return s.policy.Registration
}

// recordSignupRisk files the signup's finding as evidence on the new
// workspace. Best-effort and never a reason to refuse an account.
func (s *authService) recordSignupRisk(ctx context.Context, orgID uuid.UUID, email string, origin SignupOrigin) {
	if s.orgRisk == nil {
		return
	}
	// Two signals, not one score: a throwaway domain is evidence about the
	// account, a tagged address only describes how the signup looked.
	risk := signuprisk.Score(email, origin.IP)
	s.fileSignupFindings(ctx, orgID, "signup_disposable", orgrisk.ClassSubstantive, risk.Substantive())
	s.fileSignupFindings(ctx, orgID, "signup", orgrisk.ClassCircumstantial, risk.Circumstantial())
}

// fileSignupFindings records one class of a signup's findings as a single
// signal. Nothing is filed when that class found nothing.
func (s *authService) fileSignupFindings(ctx context.Context, orgID uuid.UUID, key string,
	class orgrisk.SignalClass, findings []signuprisk.Finding) {
	weight, reasons := 0, make([]string, 0, len(findings))
	for _, f := range findings {
		weight += f.Weight
		reasons = append(reasons, f.Reason)
	}
	if weight == 0 {
		return
	}
	if _, err := s.orgRisk.RecordSignal(ctx, orgID, orgrisk.Signal{
		Key:    key,
		Weight: weight,
		Detail: strings.Join(reasons, "; "),
		Class:  class,
		TTL:    orgrisk.DefaultSignalTTL,
	}); err != nil {
		log.Warn().Str("organization_id", orgID.String()).Str("signal", key).
			Msg("could not record the signup risk signal")
	}
}

// recordSignupOrigin persists where a signup came from and what its address
// scored. Best-effort: an account is never refused because the evidence could
// not be written, since that would turn a bookkeeping failure into a lost
// customer.
func (s *authService) recordSignupOrigin(ctx context.Context, userID uuid.UUID, email string, origin SignupOrigin) {
	if s.userRepository == nil {
		return
	}
	risk := signuprisk.Score(email, origin.IP)
	if err := s.userRepository.RecordSignupMetadata(ctx, userID,
		origin.IP, origin.UserAgent, risk.Score, signuprisk.Normalize(email)); err != nil {
		log.Warn().Err(err).Str("user_id", userID.String()).Msg("could not record signup origin")
	}
}

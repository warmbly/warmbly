package oauth

import (
	"context"
	"crypto/subtle"
	"fmt"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/models"
)

// AuthorizeRequest holds the (un-trusted) /authorize parameters.
type AuthorizeRequest struct {
	// Issuer comes from the authorization server, never from a browser parameter.
	Issuer string
	// The dashboard returns the workspace and exact permissions shown during review.
	ReviewedOrganizationID *uuid.UUID
	// Only the signed-in consent preview may fetch a public client's metadata.
	ClientIP            string
	ResponseType        string
	ClientID            string
	RedirectURI         string
	Scope               string
	State               string
	CodeChallenge       string
	CodeChallengeMethod string
	// LaunchCampaigns is the member's launch choice on the consent screen; nil takes the option's default.
	LaunchCampaigns *bool
}

// LaunchScope is granted only through the consent screen's launch option, never by a self-registered client's request alone.
const LaunchScope = models.APIPermSendCampaigns

// LaunchOption is the consent screen's opt-in to let the client start and pause campaigns.
type LaunchOption struct {
	// Allowed is false when the member's role cannot launch campaigns, so the app cannot either.
	Allowed bool `json:"allowed"`
	// Default is the option's starting state: ticked for a registered app that asked for launch, unticked for a self-registered client.
	Default bool `json:"default"`
}

// launchDefault is ticked for a registered app that asked for launch, whose request the consent screen lists.
func launchDefault(app *models.OAuthApplication, requested uint64) bool {
	return !app.DynamicallyRegistered && requested&LaunchScope != 0
}

// ConsentInfo is what the dashboard consent screen renders: who is asking, for
// what, and where they'll be sent back.
type ConsentInfo struct {
	ClientID    string `json:"client_id"`
	Name        string `json:"name"`
	Description string `json:"description"`
	LogoURL     string `json:"logo_url"`
	WebsiteURL  string `json:"website_url"`
	RedirectURI string `json:"redirect_uri"`
	// Scopes is what approving grants: the request narrowed to the approving member's role.
	Scopes []string `json:"scopes"`
	// WithheldScopes were requested but fall outside the member's role, so they are not granted.
	WithheldScopes   []string  `json:"withheld_scopes"`
	State            string    `json:"state"`
	Issuer           string    `json:"issuer"`
	OrganizationID   uuid.UUID `json:"organization_id"`
	OrganizationName string    `json:"organization_name"`
	// Verified identifies an instance-owned integration or a featured directory app.
	Verified bool `json:"verified"`
	// RequiresAllScopes is set when the integration cannot use a partial grant.
	RequiresAllScopes bool `json:"requires_all_scopes,omitempty"`
	// SelfRegistered clients choose their own names, including clients identified by URL.
	SelfRegistered bool `json:"self_registered"`
	// LaunchCampaigns is the launch option and its default; nil when this client cannot be offered it.
	LaunchCampaigns *LaunchOption `json:"launch_campaigns,omitempty"`
}

// TokenResponse is the /token success body (RFC 6749 §5.1).
type TokenResponse struct {
	AccessToken  string `json:"access_token"`
	TokenType    string `json:"token_type"`
	ExpiresIn    int    `json:"expires_in"`
	RefreshToken string `json:"refresh_token,omitempty"`
	Scope        string `json:"scope"`
}

// AccessClaims is what a validated access token resolves to, for the middleware.
type AccessClaims struct {
	GrantID        uuid.UUID
	ApplicationID  uuid.UUID
	OrganizationID uuid.UUID
	UserID         uuid.UUID
	Scopes         uint64
	// Member is the granting member's current membership.
	Member *models.OrganizationMember
}

// launchOffered reports whether consent may offer the launch opt-in: a self-registered client, or an app that asked for it.
func launchOffered(app *models.OAuthApplication, requested uint64) bool {
	return app.DynamicallyRegistered || requested&LaunchScope != 0
}

// grantableScopes narrows a request to what an app may hold and the member's role covers, adding launch only when chosen.
func grantableScopes(app *models.OAuthApplication, requested, roleCap uint64, launch bool) (granted, withheld uint64) {
	base := requested &^ LaunchScope
	granted = base & roleCap & models.AppGrantableScopes
	withheld = base &^ granted
	if launch && launchOffered(app, requested) && roleCap&LaunchScope != 0 {
		granted |= LaunchScope
	}
	return granted, withheld
}

// AuthorizeDetails validates the authorize request and returns consent info for
// a member whose role covers roleCap, or an *OAuthError describing what's wrong.
func (s *Service) AuthorizeDetails(ctx context.Context, roleCap uint64, req AuthorizeRequest) (*ConsentInfo, error) {
	app, requested, err := s.validateAuthorize(ctx, req)
	if err != nil {
		return nil, err
	}
	granted, withheld := grantableScopes(app, requested, roleCap, false)
	var launch *LaunchOption
	if launchOffered(app, requested) {
		launch = &LaunchOption{Allowed: roleCap&LaunchScope != 0, Default: launchDefault(app, requested)}
	}
	if granted == 0 && (launch == nil || !launch.Allowed) {
		return nil, errNothingGrantable()
	}
	// Rows written before the website rule existed are re-checked on the way out.
	website, werr := appWebsite(app.WebsiteURL)
	if werr != nil {
		website = ""
	}
	name := app.Name
	verified := false
	if app.DynamicallyRegistered {
		// Rows stored before these rules are held to them on the way out too.
		name = dcrClientName(app.Name)
		website = ""
	} else if app.BuiltInGraphKit() {
		verified = true
	} else if featured, ferr := s.repo.IsFeatured(ctx, app.ID); ferr == nil {
		verified = featured
	}
	return &ConsentInfo{
		ClientID:          app.ClientID,
		Name:              name,
		Description:       app.Description,
		LogoURL:           app.LogoURL,
		WebsiteURL:        website,
		RedirectURI:       req.RedirectURI,
		Scopes:            ScopeList(granted),
		WithheldScopes:    ScopeList(withheld),
		State:             req.State,
		Verified:          verified,
		RequiresAllScopes: app.BuiltInGraphKit(),
		SelfRegistered:    app.DynamicallyRegistered,
		LaunchCampaigns:   launch,
	}, nil
}

// IssueAuthorizationCode is called after the user approves consent. It re-checks
// the request, mints a single-use PKCE-bound code for this user+org carrying only
// the scopes roleCap covers, and returns the redirect URL for the browser to follow.
func (s *Service) IssueAuthorizationCode(ctx context.Context, orgID, userID uuid.UUID, roleCap uint64, req AuthorizeRequest) (string, error) {
	if req.ReviewedOrganizationID != nil && *req.ReviewedOrganizationID != orgID {
		return "", errInvalidRequest("Your workspace changed. Review the request again.")
	}
	app, requested, err := s.validateAuthorize(ctx, req)
	if err != nil {
		return "", err
	}
	if req.ReviewedOrganizationID == nil && (app.BuiltInGraphKit() || strings.HasPrefix(app.ClientID, "https://")) {
		return "", errInvalidRequest("Reload the dashboard to review this connection and its workspace.")
	}
	launch := launchDefault(app, requested)
	if req.LaunchCampaigns != nil {
		launch = *req.LaunchCampaigns
	}
	scopes, withheld := grantableScopes(app, requested, roleCap, launch)
	if app.BuiltInGraphKit() && withheld != 0 {
		if app.ID == models.GraphKitWorkspaceApplicationID {
			return "", errAccessDenied("Choose a workspace where you can manage the full GraphKit connection, or connect campaigns only.")
		}
		if app.ID == models.GraphKitMailboxApplicationID {
			return "", errAccessDenied("GraphKit needs permission to view and manage mailboxes. Ask a workspace admin to approve mailbox access.")
		}
		return "", errAccessDenied("GraphKit needs access to campaigns, contacts and webhooks. Choose another workspace or ask a workspace admin to connect it.")
	}
	if scopes == 0 {
		return "", errNothingGrantable()
	}
	code, err := randomToken(models.OAuthCodePrefix)
	if err != nil {
		return "", errServer("could not mint code")
	}
	method := ""
	if strings.TrimSpace(req.CodeChallenge) != "" {
		method = "S256"
	}
	ac := &models.OAuthAuthorizationCode{
		CodeHash:            hashToken(code),
		ApplicationID:       app.ID,
		OrganizationID:      orgID,
		UserID:              userID,
		RedirectURI:         req.RedirectURI,
		Scopes:              scopes,
		CodeChallenge:       req.CodeChallenge,
		CodeChallengeMethod: method,
		ExpiresAt:           time.Now().UTC().Add(models.OAuthAuthorizationCodeTTL),
	}
	if err := s.repo.CreateAuthorizationCode(ctx, ac); err != nil {
		return "", errServer("could not store code")
	}
	return buildRedirect(req.RedirectURI, code, req.State, req.Issuer), nil
}

// validateAuthorize enforces response_type=code, a known active client, a
// registered redirect, mandatory PKCE (S256), and a scope set within the app's grant.
func (s *Service) validateAuthorize(ctx context.Context, req AuthorizeRequest) (*models.OAuthApplication, uint64, error) {
	if req.ResponseType != "code" {
		return nil, 0, errInvalidRequest("response_type must be 'code'")
	}
	clientID := strings.TrimSpace(req.ClientID)
	app, err := s.repo.GetApplicationByClientID(ctx, clientID)
	if err != nil {
		return nil, 0, errServer("client lookup failed")
	}
	if strings.HasPrefix(clientID, "https://") {
		app, err = s.metadataClient(ctx, clientID, req, app)
		if err != nil {
			return nil, 0, err
		}
	}
	if app == nil || !app.Usable() {
		return nil, 0, errUnauthorizedClient("unknown, disabled or suspended client")
	}
	if !redirectAllowed(app, req.RedirectURI) {
		return nil, 0, errInvalidRequest("redirect_uri does not match a registered URI")
	}
	// Public clients hold no secret, so PKCE is the only thing binding the code to
	// the caller: it is mandatory for them (and S256-only for everyone).
	if app.IsPublic && strings.TrimSpace(req.CodeChallenge) == "" {
		return nil, 0, errInvalidRequest("code_challenge is required for public clients")
	}
	if strings.TrimSpace(req.CodeChallenge) != "" && req.CodeChallengeMethod != "S256" {
		return nil, 0, errInvalidRequest("code_challenge_method must be 'S256'")
	}
	mask, unknown := parseClientScopes(req.Scope)
	if len(unknown) > 0 {
		return nil, 0, errInvalidScope("unknown scope: " + strings.Join(unknown, " "))
	}
	// Only previews and legacy dashboards take defaults.
	if mask == 0 && req.ReviewedOrganizationID == nil {
		mask = app.Scopes
	}
	// A self-registered client's launch-only approval names the opt-in, not a registered base scope.
	if app.DynamicallyRegistered && mask == LaunchScope && req.LaunchCampaigns != nil && *req.LaunchCampaigns {
		mask = 0
	}
	if mask&^app.Scopes != 0 {
		return nil, 0, errInvalidScope("requested scope exceeds what this app may request")
	}
	if app.BuiltInGraphKit() && !models.GraphKitScopesMatch(app.ID, mask) {
		return nil, 0, errInvalidScope("GraphKit requires its full set of permissions")
	}
	return app, mask, nil
}

// ExchangeCode handles grant_type=authorization_code: authenticate the client,
// atomically consume the code, verify redirect + PKCE, and issue tokens.
func (s *Service) ExchangeCode(ctx context.Context, clientID, clientSecret, code, redirectURI, codeVerifier string) (*TokenResponse, error) {
	app, err := s.authenticateClient(ctx, clientID, clientSecret)
	if err != nil {
		return nil, err
	}
	ac, err := s.repo.TakeAuthorizationCode(ctx, hashToken(code))
	if err != nil {
		return nil, errServer("code lookup failed")
	}
	if ac == nil {
		return nil, errInvalidGrant("invalid or expired authorization code")
	}
	if ac.ApplicationID != app.ID {
		return nil, errInvalidGrant("authorization code was issued to a different client")
	}
	if app.BuiltInGraphKit() && (!models.GraphKitScopesMatch(app.ID, ac.Scopes) || ac.Scopes&^app.Scopes != 0) {
		return nil, errInvalidGrant("GraphKit requires its full set of permissions")
	}
	if ac.RedirectURI != redirectURI {
		return nil, errInvalidGrant("redirect_uri does not match the authorization request")
	}
	// A public client's code must carry a PKCE challenge (validateAuthorize enforces
	// this at issue time; re-check here so a code can never be exchanged without it).
	if app.IsPublic && ac.CodeChallenge == "" {
		return nil, errInvalidGrant("PKCE is required for public clients")
	}
	// If the authorize request bound a PKCE challenge, the verifier must match.
	if ac.CodeChallenge != "" && !verifyPKCE(codeVerifier, ac.CodeChallenge) {
		return nil, errInvalidGrant("PKCE verification failed")
	}
	resp, err := s.issueGrant(ctx, app.ID, ac.OrganizationID, ac.UserID, ac.Scopes)
	if err != nil || ac.Scopes&LaunchScope == 0 {
		return resp, err
	}
	// A launch withdrawal clears codes before grants, so re-reading the code after storing the grant closes the race.
	now, rerr := s.repo.AuthorizationCodeScopes(ctx, ac.ID)
	if rerr != nil {
		// The tokens are never handed out, so the stored grant is unusable.
		return nil, errServer("could not store grant")
	}
	if now&LaunchScope == 0 {
		// Only this exchange's grant: a newer approval of the app keeps what the member chose then.
		if derr := s.repo.DropGrantScopesByAccessHash(ctx, hashToken(resp.AccessToken), LaunchScope); derr != nil {
			return nil, errServer("could not store grant")
		}
		resp.Scope = ScopeString(ac.Scopes &^ LaunchScope)
	}
	return resp, nil
}

// GraphKit needs the complete grant on both rotation and a retry within the reuse grace.
func refreshScopes(g *models.OAuthAccessGrant) (uint64, error) {
	scopes := g.Scopes & models.APIPermissionsFor(g.Holder) & models.AppGrantableScopes
	if g.ApplicationID == models.GraphKitWorkspaceApplicationID && !models.CanUseGraphKitWorkspace(g.Holder, g.Scopes) {
		return 0, errInvalidGrant("The member needs permission to manage the paired GraphKit workspace")
	}
	if required := models.GraphKitRequiredScopes(g.ApplicationID); required != 0 && (g.Holder.IsRestricted() || !models.GraphKitScopesMatch(g.ApplicationID, g.Scopes) || scopes != g.Scopes) {
		return 0, errInvalidGrant("GraphKit requires workspace-wide access and its full set of permissions")
	}
	if scopes == 0 {
		return 0, errInvalidGrant("the member who authorized this app no longer holds any of its permissions")
	}
	return scopes, nil
}

// RefreshToken handles grant_type=refresh_token with rotation: the presented
// refresh token is consumed and a fresh access+refresh pair issued. Within
// OAuthRefreshReuseGrace the replaced token answers with that same pair.
func (s *Service) RefreshToken(ctx context.Context, clientID, clientSecret, refreshToken string) (*TokenResponse, error) {
	app, err := s.authenticateClient(ctx, clientID, clientSecret)
	if err != nil {
		return nil, err
	}
	g, err := s.repo.GetGrantByRefreshTokenHash(ctx, hashToken(refreshToken))
	if err != nil {
		return nil, errServer("token lookup failed")
	}
	if g == nil {
		return s.replayRotation(ctx, app.ID, refreshToken)
	}
	if g.RevokedAt != nil || g.ApplicationID != app.ID {
		return nil, errInvalidGrant("invalid refresh token")
	}
	if g.RefreshExpiresAt != nil && g.RefreshExpiresAt.Before(time.Now().UTC()) {
		return nil, errInvalidGrant("refresh token expired")
	}
	scopes, err := refreshScopes(g)
	if err != nil {
		return nil, err
	}
	access, err := randomToken(models.OAuthAccessTokenPrefix)
	if err != nil {
		return nil, errServer("could not mint token")
	}
	refresh, err := randomToken(models.OAuthRefreshTokenPrefix)
	if err != nil {
		return nil, errServer("could not mint token")
	}
	accessExp := time.Now().UTC().Add(models.OAuthAccessTokenTTL)
	refreshExp := time.Now().UTC().Add(models.OAuthRefreshTokenTTL)
	sealed, err := sealReplay(g.ID, refreshToken, replayPair{Access: access, Refresh: refresh})
	if err != nil {
		return nil, errServer("could not mint token")
	}
	rotated, err := s.repo.RotateGrantTokens(ctx, g.ID, g.RefreshTokenHash, hashToken(access), hashToken(refresh), sealed, accessExp, &refreshExp)
	if err != nil {
		return nil, errServer("could not rotate token")
	}
	if !rotated {
		return s.replayRotation(ctx, app.ID, refreshToken)
	}
	return &TokenResponse{
		AccessToken:  access,
		TokenType:    "Bearer",
		ExpiresIn:    int(models.OAuthAccessTokenTTL.Seconds()),
		RefreshToken: refresh,
		Scope:        ScopeString(scopes),
	}, nil
}

// RevokeToken revokes the grant behind an access or refresh token (RFC 7009).
// Per spec it succeeds even for an unknown token.
func (s *Service) RevokeToken(ctx context.Context, clientID, clientSecret, token string) error {
	app, err := s.authenticateClient(ctx, clientID, clientSecret)
	if err != nil {
		return err
	}
	revoked, err := s.repo.RevokeGrantByTokenHash(ctx, app.ID, hashToken(token))
	if err != nil {
		return err
	}
	s.auditRevoked(ctx, revoked, models.OAuthRevokedByClient)
	if app.ID == models.GraphKitWorkspaceApplicationID && s.graphKitRevoked != nil {
		for _, grant := range revoked {
			s.graphKitRevoked(ctx, grant.OrganizationID)
		}
	}
	// The org may have lost its last grant — reconcile removes its app endpoint.
	s.ReconcileAppEndpoints(ctx, app.ID)
	return nil
}

// ValidateAccessToken resolves a bearer access token to its grant if the grant
// is active and unexpired. Used by the request-auth middleware.
func (s *Service) ValidateAccessToken(ctx context.Context, token string) (*AccessClaims, error) {
	if !strings.HasPrefix(token, models.OAuthAccessTokenPrefix) {
		return nil, fmt.Errorf("not an oauth access token")
	}
	g, err := s.repo.GetGrantByAccessTokenHash(ctx, hashToken(token))
	if err != nil {
		return nil, err
	}
	if g == nil || g.RevokedAt != nil || g.AccessExpiresAt.Before(time.Now().UTC()) {
		return nil, fmt.Errorf("invalid or expired access token")
	}
	if g.ApplicationID == models.GraphKitWorkspaceApplicationID && !models.CanUseGraphKitWorkspace(g.Holder, g.Scopes) {
		return nil, fmt.Errorf("inactive GraphKit workspace grant")
	}
	// A token never acts beyond what its member's role covers now.
	return &AccessClaims{
		GrantID:        g.ID,
		ApplicationID:  g.ApplicationID,
		OrganizationID: g.OrganizationID,
		UserID:         g.UserID,
		Scopes:         g.Scopes & models.APIPermissionsFor(g.Holder) & models.AppGrantableScopes,
		Member:         g.Holder,
	}, nil
}

// issueGrant mints and stores a new access+refresh token pair.
func (s *Service) issueGrant(ctx context.Context, appID, orgID, userID uuid.UUID, scopes uint64) (*TokenResponse, error) {
	access, err := randomToken(models.OAuthAccessTokenPrefix)
	if err != nil {
		return nil, errServer("could not mint token")
	}
	refresh, err := randomToken(models.OAuthRefreshTokenPrefix)
	if err != nil {
		return nil, errServer("could not mint token")
	}
	refreshExp := time.Now().UTC().Add(models.OAuthRefreshTokenTTL)
	g := &models.OAuthAccessGrant{
		ApplicationID:    appID,
		OrganizationID:   orgID,
		UserID:           userID,
		Scopes:           scopes,
		AccessTokenHash:  hashToken(access),
		RefreshTokenHash: hashToken(refresh),
		AccessExpiresAt:  time.Now().UTC().Add(models.OAuthAccessTokenTTL),
		RefreshExpiresAt: &refreshExp,
	}
	if err := s.repo.CreateAccessGrant(ctx, g); err != nil {
		return nil, errServer("could not store grant")
	}
	// Newly-authorized org: materialize the app's webhook endpoint for it (scoped
	// to the granted permissions). Best-effort.
	s.ReconcileAppEndpoints(ctx, appID)
	return &TokenResponse{
		AccessToken:  access,
		TokenType:    "Bearer",
		ExpiresIn:    int(models.OAuthAccessTokenTTL.Seconds()),
		RefreshToken: refresh,
		Scope:        ScopeString(scopes),
	}, nil
}

// authenticateClient resolves and authenticates the OAuth client. Confidential
// clients present a matching secret; public clients (PKCE, no secret — every
// dynamically-registered MCP client) present none, and their identity is proven
// by the PKCE verifier at code exchange instead.
func (s *Service) authenticateClient(ctx context.Context, clientID, clientSecret string) (*models.OAuthApplication, error) {
	app, err := s.repo.GetApplicationByClientID(ctx, strings.TrimSpace(clientID))
	if err != nil {
		return nil, errServer("client lookup failed")
	}
	if app == nil || !app.Usable() {
		return nil, errInvalidClient("unknown, disabled or suspended client")
	}
	if app.IsPublic {
		return app, nil
	}
	if clientSecret == "" || app.ClientSecretHash == "" ||
		subtle.ConstantTimeCompare([]byte(hashToken(clientSecret)), []byte(app.ClientSecretHash)) != 1 {
		return nil, errInvalidClient("invalid client credentials")
	}
	return app, nil
}

// redirectAllowed matches a registered URI exactly, except that a public client's loopback port may vary (RFC 8252 section 7.3).
func redirectAllowed(app *models.OAuthApplication, uri string) bool {
	uri = strings.TrimSpace(uri)
	if uri == "" {
		return false
	}
	if slices.Contains(app.RedirectURIs, uri) {
		return true
	}
	if !app.IsPublic {
		return false
	}
	want, ok := portlessLoopback(uri)
	return ok && slices.ContainsFunc(app.RedirectURIs, func(r string) bool {
		got, ok := portlessLoopback(r)
		return ok && got == want
	})
}

// portlessLoopback returns a loopback redirect URI without its port, and false for any other URI.
func portlessLoopback(uri string) (string, bool) {
	u, err := url.Parse(uri)
	if err != nil || !isLoopbackRedirect(u) || u.User != nil || strings.Contains(uri, "#") {
		return "", false
	}
	u.Host = strings.TrimSuffix(u.Host, ":"+u.Port())
	return u.String(), true
}

// RFC 9207 lets a client serving several instances bind the code to its issuer.
func buildRedirect(redirectURI, code, state, issuer string) string {
	u, err := url.Parse(redirectURI)
	if err != nil {
		return redirectURI
	}
	q := u.Query()
	q.Set("code", code)
	if issuer != "" {
		q.Set("iss", issuer)
	}
	if state != "" {
		q.Set("state", state)
	}
	u.RawQuery = q.Encode()
	return u.String()
}

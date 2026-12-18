package models

import (
	"time"

	"github.com/google/uuid"
)

// OAuth2 authorization server domain types. Apps register as OAuth clients;
// users grant them scoped access via the authorization-code flow (client secret
// required, PKCE optional); the issued access token carries an API-permission
// bitmask (Scopes) and authenticates API calls through the same gates as an API key.

type OAuthAppStatus string

// Existing campaign and mailbox grants stay independent of the two-way workspace grant.
var (
	GraphKitWorkspaceApplicationID = uuid.MustParse("19ff72d9-a1c9-46e1-bd42-d7f5301e1a1e")
	GraphKitOAuthApplicationID     = uuid.MustParse("0a4d027d-145d-4f58-9fdc-cfe369c0e379")
	GraphKitMailboxApplicationID   = uuid.MustParse("7e2e17ba-bd6e-4dbd-9b96-2d46d725b802")
)

const GraphKitOAuthScopes = APIPermReadCampaigns | APIPermWriteCampaigns | APIPermReadContacts |
	APIPermWriteContacts | APIPermBulkContacts | APIPermWebhooks

const GraphKitWorkspaceScopes = GraphKitOAuthScopes | APIPermReadEmails | APIPermWriteEmails |
	APIPermReadUnibox | APIPermWriteUnibox | APIPermReadAnalytics | APIPermBulkCampaigns | APIPermSendCampaigns |
	APIPermReadTemplates | APIPermWriteTemplates | APIPermReadCRM | APIPermWriteCRM | APIPermReadAuditLogs |
	APIPermIntegrations | APIPermWarmupRouting | APIPermAIAgent | APIPermAIResearch | APIPermManageReports |
	APIPermImportTools | APIPermReadStore | APIPermManageStore | APIPermReadSocial | APIPermManageSocial | APIPermReadTeam

func GraphKitCallbackApp(id uuid.UUID) bool {
	return id == GraphKitOAuthApplicationID || id == GraphKitWorkspaceApplicationID
}

// Launch can be withheld at consent or withdrawn independently.
func GraphKitScopesMatch(id uuid.UUID, scopes uint64) bool {
	if id == GraphKitWorkspaceApplicationID {
		scopes |= APIPermSendCampaigns
	}
	return scopes == GraphKitRequiredScopes(id)
}

// A paired workspace must retain its complete role, including billing, on each use.
func CanUseGraphKitWorkspace(member *OrganizationMember, scopes uint64) bool {
	return member != nil && !member.IsRestricted() && member.HasPermission(PermManageBilling) &&
		GraphKitScopesMatch(GraphKitWorkspaceApplicationID, scopes) && HasAPIPermission(APIPermissionsFor(member), scopes)
}

// GraphKitRequiredScopes returns zero for other applications.
func GraphKitRequiredScopes(id uuid.UUID) uint64 {
	switch id {
	case GraphKitWorkspaceApplicationID:
		return GraphKitWorkspaceScopes
	case GraphKitOAuthApplicationID:
		return GraphKitOAuthScopes
	case GraphKitMailboxApplicationID:
		return APIPermReadEmails | APIPermWriteEmails
	default:
		return 0
	}
}

func (a *OAuthApplication) BuiltInGraphKit() bool {
	return GraphKitRequiredScopes(a.ID) != 0 && a.OrganizationID == uuid.Nil && a.IsPublic && !a.DynamicallyRegistered
}

const (
	OAuthAppActive   OAuthAppStatus = "active"
	OAuthAppDisabled OAuthAppStatus = "disabled"
)

// Credential prefixes mirror the api_keys `wmbly_` convention so a leaked token
// is greppable and self-describing.
const (
	OAuthClientIDPrefix     = "wmcid_"
	OAuthClientSecretPrefix = "wmcs_"
	OAuthAccessTokenPrefix  = "wmat_"
	OAuthRefreshTokenPrefix = "wmrt_"
	OAuthCodePrefix         = "wmac_"
)

// Lifetimes. The authorization code is single-use and short; access tokens are
// short-lived; refresh tokens are long-lived and rotate on every exchange.
const (
	OAuthAuthorizationCodeTTL = 10 * time.Minute
	OAuthAccessTokenTTL       = time.Hour
	OAuthRefreshTokenTTL      = 90 * 24 * time.Hour
	// OAuthRefreshReuseGrace is how long a replaced refresh token still answers with the pair that replaced it.
	OAuthRefreshReuseGrace = 30 * time.Second
)

// OAuthGrantRevokeReason records why a grant ended, stored in oauth_access_grants.revoked_reason.
type OAuthGrantRevokeReason string

const (
	OAuthRevokedRefreshReuse    OAuthGrantRevokeReason = "refresh_token_reuse"
	OAuthRevokedByClient        OAuthGrantRevokeReason = "client_revoked"
	OAuthRevokedByMember        OAuthGrantRevokeReason = "member_revoked"
	OAuthRevokedByWorkspace     OAuthGrantRevokeReason = "workspace_revoked"
	OAuthRevokedMemberRemoved   OAuthGrantRevokeReason = "member_removed"
	OAuthRevokedPasswordChanged OAuthGrantRevokeReason = "password_changed"
	OAuthRevokedByOperator      OAuthGrantRevokeReason = "operator_revoked"
)

// OAuthRevokedGrant names a grant a revocation just ended, for its audit entry.
type OAuthRevokedGrant struct {
	ID             uuid.UUID
	ApplicationID  uuid.UUID
	OrganizationID uuid.UUID
	UserID         uuid.UUID
}

// OAuthApplication is a registered third-party OAuth client.
type OAuthApplication struct {
	ID               uuid.UUID `json:"id"`
	OrganizationID   uuid.UUID `json:"organization_id"`
	CreatedBy        uuid.UUID `json:"created_by"`
	Name             string    `json:"name"`
	Description      string    `json:"description"`
	LogoURL          string    `json:"logo_url"`
	WebsiteURL       string    `json:"website_url"`
	ClientID         string    `json:"client_id"`
	ClientSecretHash string    `json:"-"`
	RedirectURIs     []string  `json:"redirect_uris"`
	// AllowedWebhookDomains constrains the host of any webhook endpoint this app
	// registers (subdomain-inclusive: ".acme.com" matches subdomains, "acme.com"
	// is exact). Empty = the app cannot register webhooks.
	AllowedWebhookDomains []string `json:"allowed_webhook_domains"`
	// App-level webhook subscription (the GitHub/Slack-app model). When WebhookURL
	// is set, every org that authorizes this app automatically receives the
	// subscribed events at WebhookURL, scoped to the permissions that org granted,
	// signed with WebhookSecret. WebhookEvents empty = all non-firehose events the
	// grant's scopes allow. The URL host must be within AllowedWebhookDomains.
	WebhookURL    string         `json:"webhook_url"`
	WebhookEvents []string       `json:"webhook_events"`
	WebhookSecret string         `json:"-"`
	Scopes        uint64         `json:"scopes"`
	Status        OAuthAppStatus `json:"status"`
	// IsPublic marks a client that authenticates with PKCE and no secret (native
	// apps, and every MCP client registered via Dynamic Client Registration). The
	// token endpoint accepts no secret for these and PKCE is mandatory.
	IsPublic bool `json:"is_public"`
	// DynamicallyRegistered marks self-registration via RFC 7591 or a client ID metadata document.
	DynamicallyRegistered bool `json:"dynamically_registered"`
	// SuspendedAt is an operator's suspension; the owner cannot lift it.
	SuspendedAt     *time.Time `json:"suspended_at,omitempty"`
	SuspendedReason string     `json:"suspended_reason,omitempty"`
	CreatedAt       time.Time  `json:"created_at"`
	UpdatedAt       time.Time  `json:"updated_at"`
}

// Usable reports whether the app may authorize, issue or accept tokens.
func (a *OAuthApplication) Usable() bool {
	return a.Status == OAuthAppActive && a.SuspendedAt == nil
}

// OAuthApplicationWithSecret is returned exactly once, on create or secret
// rotation; the plaintext secret is never stored or shown again.
type OAuthApplicationWithSecret struct {
	OAuthApplication
	ClientSecret string `json:"client_secret,omitempty"`
}

// OAuthApplicationWrite is the create/update payload from the developer UI.
// WebhookSecret is server-generated (returned once on set/rotate), never set here.
type OAuthApplicationWrite struct {
	Name                  string   `json:"name"`
	Description           string   `json:"description"`
	LogoURL               string   `json:"logo_url"`
	WebsiteURL            string   `json:"website_url"`
	RedirectURIs          []string `json:"redirect_uris"`
	AllowedWebhookDomains []string `json:"allowed_webhook_domains"`
	WebhookURL            string   `json:"webhook_url"`
	WebhookEvents         []string `json:"webhook_events"`
	Scopes                uint64   `json:"scopes"`
}

// OAuthGrantOrg is one org that has an active grant for an app, with the union
// of scopes that org granted (across its users). Drives app-webhook materialization.
type OAuthGrantOrg struct {
	OrgID  uuid.UUID
	Scopes uint64
}

// OAuthAuthorizationCode is a single-use code bound to a PKCE challenge and the
// exact scopes/redirect the user consented to.
type OAuthAuthorizationCode struct {
	ID                  uuid.UUID
	CodeHash            string
	ApplicationID       uuid.UUID
	OrganizationID      uuid.UUID
	UserID              uuid.UUID
	RedirectURI         string
	Scopes              uint64
	CodeChallenge       string
	CodeChallengeMethod string
	UsedAt              *time.Time
	ExpiresAt           time.Time
	CreatedAt           time.Time
}

// OAuthAccessGrant is an issued access+refresh token pair (tokens stored hashed).
type OAuthAccessGrant struct {
	ID               uuid.UUID  `json:"id"`
	ApplicationID    uuid.UUID  `json:"application_id"`
	OrganizationID   uuid.UUID  `json:"organization_id"`
	UserID           uuid.UUID  `json:"user_id"`
	Scopes           uint64     `json:"scopes"`
	AccessTokenHash  string     `json:"-"`
	RefreshTokenHash string     `json:"-"`
	AccessExpiresAt  time.Time  `json:"access_expires_at"`
	RefreshExpiresAt *time.Time `json:"refresh_expires_at,omitempty"`
	RevokedAt        *time.Time `json:"revoked_at,omitempty"`
	LastUsedAt       *time.Time `json:"last_used_at,omitempty"`
	CreatedAt        time.Time  `json:"created_at"`
	// Holder is the granting member's current membership, read with the token.
	Holder *OrganizationMember `json:"-"`
	// ReplaySealed is the last rotation's pair, read only within the reuse grace.
	ReplaySealed string `json:"-"`
}

// OAuthAuthorizedApp is one row in a user's "apps you've authorized" list (a
// grant joined to its application's display fields).
type OAuthAuthorizedApp struct {
	ApplicationID uuid.UUID  `json:"application_id"`
	Name          string     `json:"name"`
	LogoURL       string     `json:"logo_url"`
	WebsiteURL    string     `json:"website_url"`
	Scopes        uint64     `json:"scopes"`
	AuthorizedAt  time.Time  `json:"authorized_at"`
	LastUsedAt    *time.Time `json:"last_used_at,omitempty"`
	// SelfRegistered marks a client that registered itself (RFC 7591), which is how MCP agents connect.
	SelfRegistered bool `json:"self_registered"`
	// LaunchCampaigns is the member's consent to let the app start and pause campaigns.
	LaunchCampaigns bool `json:"launch_campaigns"`
}

// OAuthMemberAuthorization is one member's live authorization of an app, as a workspace admin sees it.
type OAuthMemberAuthorization struct {
	ApplicationID uuid.UUID  `json:"application_id"`
	Name          string     `json:"name"`
	LogoURL       string     `json:"logo_url"`
	WebsiteURL    string     `json:"website_url"`
	UserID        uuid.UUID  `json:"user_id"`
	UserEmail     string     `json:"user_email"`
	UserName      string     `json:"user_name"`
	Scopes        uint64     `json:"scopes"`
	AuthorizedAt  time.Time  `json:"authorized_at"`
	LastUsedAt    *time.Time `json:"last_used_at,omitempty"`
	// LaunchCampaigns is the member's consent to let the app start and pause campaigns.
	LaunchCampaigns bool `json:"launch_campaigns"`
}

// OAuthDeveloperBlock stops a workspace or a person from registering or
// publishing OAuth apps. Exactly one of OrganizationID and UserID is set.
type OAuthDeveloperBlock struct {
	ID               uuid.UUID  `json:"id"`
	OrganizationID   *uuid.UUID `json:"organization_id,omitempty"`
	OrganizationName string     `json:"organization_name,omitempty"`
	UserID           *uuid.UUID `json:"user_id,omitempty"`
	UserEmail        string     `json:"user_email,omitempty"`
	Reason           string     `json:"reason"`
	BlockedByEmail   string     `json:"blocked_by_email,omitempty"`
	CreatedAt        time.Time  `json:"created_at"`
}

// OAuthDeveloperAccess is what a workspace may do with OAuth apps right now.
type OAuthDeveloperAccess struct {
	Blocked bool   `json:"blocked"`
	Reason  string `json:"reason,omitempty"`
}

// AdminOAuthApp is an app as the operator's moderation list shows it.
type AdminOAuthApp struct {
	ID               uuid.UUID       `json:"id"`
	BuiltIn          bool            `json:"built_in,omitempty"`
	OrganizationID   uuid.UUID       `json:"organization_id"`
	OrganizationName string          `json:"organization_name"`
	CreatedBy        uuid.UUID       `json:"created_by"`
	CreatedByEmail   string          `json:"created_by_email"`
	Name             string          `json:"name"`
	Description      string          `json:"description"`
	LogoURL          string          `json:"logo_url"`
	WebsiteURL       string          `json:"website_url"`
	ClientID         string          `json:"client_id"`
	RedirectURIs     []string        `json:"redirect_uris"`
	WebhookURL       string          `json:"webhook_url"`
	Permissions      []APIPermission `json:"permissions"`
	Status           OAuthAppStatus  `json:"status"`
	IsPublic         bool            `json:"is_public"`
	SuspendedAt      *time.Time      `json:"suspended_at,omitempty"`
	SuspendedReason  string          `json:"suspended_reason,omitempty"`
	Installs         int             `json:"installs"`
	ListingSlug      string          `json:"listing_slug,omitempty"`
	ListingStatus    string          `json:"listing_status,omitempty"`
	OrgBlocked       bool            `json:"org_blocked"`
	CreatorBlocked   bool            `json:"creator_blocked"`
	CreatedAt        time.Time       `json:"created_at"`
}

// AdminOAuthAppSearch filters the moderation list. Status is active,
// disabled or suspended.
type AdminOAuthAppSearch struct {
	Q      string `form:"q"`
	Status string `form:"status"`
	Limit  int    `form:"limit"`
	Offset int    `form:"-"`
}

type AdminOAuthAppsResult struct {
	Data       []AdminOAuthApp `json:"data"`
	Pagination Pagination      `json:"pagination"`
}

// CreateOAuthDeveloperBlock is the operator's block request: a workspace or a
// person, a reason, and whether to suspend the apps they already have.
type CreateOAuthDeveloperBlock struct {
	OrganizationID *uuid.UUID `json:"organization_id"`
	UserID         *uuid.UUID `json:"user_id"`
	Reason         string     `json:"reason"`
	SuspendApps    bool       `json:"suspend_apps"`
}

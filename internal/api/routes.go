package api

import (
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/gin-contrib/cors"
	"github.com/gin-gonic/gin"
	"github.com/warmbly/warmbly/internal/api/handler"
	"github.com/warmbly/warmbly/internal/api/handler/grouph"
	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/attachmenttype"
)

// splitCSV parses a comma-separated env list, dropping empty entries.
func splitCSV(value string) []string {
	out := make([]string, 0, 4)
	for _, part := range strings.Split(value, ",") {
		if trimmed := strings.TrimSpace(part); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func Run(
	h *handler.Handler,
	m *middleware.Handler,
	oidcm *middleware.OidcHandler,
	addr, ginMode string,
	allowedOrigins []string,
) *gin.Engine {
	gin.SetMode(ginMode)

	// gin.Default() is Logger plus gin's own Recovery; the recovery here is
	// ours, which reports the panic with its request context before returning
	// the same 500. Everything else about the pair is unchanged.
	r := gin.New()
	r.Use(middleware.RequestLogger())
	r.Use(middleware.Recovery())

	// Gin trusts every proxy by default, which makes X-Forwarded-For (and so
	// c.ClientIP()) attacker-controlled: forged values reach the captcha
	// verifier, session records, audit rows, and the API-key IP allowlist.
	// Default to trusting nothing and honor the header only for the CIDRs an
	// operator names in TRUSTED_PROXIES.
	if proxies := splitCSV(os.Getenv("TRUSTED_PROXIES")); len(proxies) > 0 {
		if err := r.SetTrustedProxies(proxies); err != nil {
			log.Fatalf("invalid TRUSTED_PROXIES: %v", err)
		}
	} else {
		_ = r.SetTrustedProxies(nil)
	}

	// Registered before every route, including the public ones below, so the
	// headers reach the OAuth bouncer pages and /public as well as the API.
	r.Use(middleware.SecurityHeaders())

	r.Use(middleware.RequestIDMiddleware())
	r.Use(middleware.RequestHeaders(), middleware.SingleValuedQuery())
	r.Use(middleware.APIVersionMiddleware(middleware.APIVersion))

	r.GET("/health", func(c *gin.Context) {
		c.JSON(200, gin.H{"status": "ok"})
	})

	// Public inbound webhooks for third-party integrations. Auth is the
	// per-org secret embedded in the URL path, minted at connect time and
	// rotatable from the dashboard.
	r.POST("/api/v1/integrations/inbound/calendly/:secret", h.InboundCalendly)
	r.POST("/api/v1/integrations/inbound/cal-com/:secret", h.InboundCalCom)
	r.POST("/api/v1/integrations/inbound/clay/:secret", h.InboundClay)
	// Generic per-automation inbound trigger: the token in the path is the
	// credential, resolving to one automation that runs with the JSON body.
	r.POST("/api/v1/integrations/inbound/automation/:token", h.InboundAutomation)
	// Slack app request URLs. No session: every request is verified against
	// SLACK_SIGNING_SECRET before its body is parsed.
	r.POST("/api/v1/integrations/slack/events", h.SlackEvents)
	// Microsoft Graph change notifications, one URL per mailbox, each item
	// authenticated by the client state issued for that mailbox.
	r.POST("/api/v1/mailbox-push/graph/:emailId", h.MailboxPushGraph)
	// Gmail watch notifications from a Pub/Sub push subscription, each request
	// carrying a Google-signed token for the configured service account.
	r.POST("/api/v1/mailbox-push/gmail", h.MailboxPushGmail)
	r.POST("/api/v1/integrations/slack/interactivity", h.SlackInteractivity)
	// HubSpot app webhooks: one URL for every portal, authenticated by the
	// X-HubSpot-Signature-v3 HMAC over the client secret.
	r.POST("/api/v1/integrations/hubspot/webhooks", h.HubSpotWebhook)
	// The Warmbly card on HubSpot records and the "Add to Warmbly campaign"
	// workflow action, all signed by HubSpot with the app's client secret.
	r.POST("/api/v1/integrations/hubspot/app/card", h.HubSpotCard)
	r.POST("/api/v1/integrations/hubspot/app/enroll", h.HubSpotCardEnroll)
	r.POST("/api/v1/integrations/hubspot/app/pause", h.HubSpotCardPause)
	r.POST("/api/v1/integrations/hubspot/actions/enroll", h.HubSpotActionEnroll)
	r.POST("/api/v1/integrations/hubspot/actions/campaigns", h.HubSpotActionCampaigns)
	// Pipedrive webhooks, one URL per connection, authenticated by a Basic auth
	// password derived from the connection and the app's client secret.
	r.POST("/api/v1/integrations/pipedrive/webhooks/:connectionId", h.PipedriveWebhook)
	// The Warmbly panel on Pipedrive person and deal pages and its two modals,
	// each signed by Pipedrive with a JWT over the app's client secret.
	r.GET("/api/v1/integrations/pipedrive/app/panel", h.PipedrivePanel)
	r.POST("/api/v1/integrations/pipedrive/app/panel", h.PipedrivePanel)
	r.GET("/api/v1/integrations/pipedrive/app/enroll", h.PipedriveEnroll)
	r.POST("/api/v1/integrations/pipedrive/app/enroll", h.PipedriveEnroll)
	r.GET("/api/v1/integrations/pipedrive/app/pause", h.PipedrivePause)
	r.POST("/api/v1/integrations/pipedrive/app/pause", h.PipedrivePause)

	// OAuth 2.1 authorization-server discovery (RFC 8414): public + unversioned.
	r.GET("/.well-known/oauth-authorization-server", h.OAuthServerMetadata)

	// OAuth 2.1 protected-resource metadata (RFC 9728) for the MCP endpoint. An
	// MCP client is pointed here by the WWW-Authenticate challenge on /v1/mcp; the
	// path-suffixed form covers clients that build the URL from the resource path.
	r.GET("/.well-known/oauth-protected-resource", h.OAuthProtectedResourceMetadata)
	r.GET("/.well-known/oauth-protected-resource/v1/mcp", h.OAuthProtectedResourceMetadata)

	// Public blob objects (avatars, org logos) when the filesystem storage
	// backend is used. The S3 backend serves these from object storage
	// directly, so this route is only exercised under BLOB_PROVIDER=filesystem.
	r.GET("/public/*key", h.ServePublicObject)

	// Joining the fleet. The script is public (it does nothing without a
	// token); the enrolment endpoint is the only one reachable with the join
	// token rather than an operator session, because the machine running it
	// has no credentials yet. The token joins any number of machines until it
	// expires or is replaced by a newly issued one.
	r.GET("/join.sh", h.ServeJoinScript)
	r.POST("/api/v1/fleet/join", m.PublicIPRateLimitMiddleware(), h.FleetJoin)

	// Public OAuth-bouncer pages used by the mailbox onboarding popup.
	// The provider redirects here; the page postMessages the code/state
	// back to the SPA opener which then calls /emails/onboarding/oauth/finish.
	r.GET("/addresses/google/callback", h.EmailOAuthCallbackGmail)
	r.GET("/addresses/outlook/callback", h.EmailOAuthCallbackOutlook)
	// A linked instance's brokered sign-in opens here first: the page names who is asking and binds the browser.
	r.GET("/addresses/connect", m.PublicIPRateLimitMiddleware(), h.PoolLinkOAuthConsentPage)
	r.POST("/addresses/connect/continue", m.PublicIPRateLimitMiddleware(), h.PoolLinkOAuthContinue)
	// A Partnership sign-in link opens here; the page names the workspace asking and binds the browser.
	r.GET("/addresses/link/:token", m.PublicIPRateLimitMiddleware(), h.MailboxConnectLinkPage)
	r.POST("/addresses/link/:token/continue", m.PublicIPRateLimitMiddleware(), h.MailboxConnectLinkContinue)

	// Public OAuth callback bouncer for third-party integrations (HubSpot,
	// Slack, Google, Pipedrive, …). The provider redirects here; the page
	// postMessages code+state to the SPA opener, which calls oauth/finish.
	r.GET("/integrations/oauth/callback", h.IntegrationOAuthCallback)

	// Public recipient unsubscribe (RFC 8058 one-click and the link in the
	// email). The path token is signed per recipient; GET only shows a
	// confirm page, POST suppresses. Unauthenticated by design.
	r.GET("/unsubscribe/:token", m.PublicIPRateLimitMiddleware(), h.UnsubscribePage)
	r.POST("/unsubscribe/:token", m.PublicIPRateLimitMiddleware(), h.UnsubscribeSubmit)
	r.POST("/unsubscribe/:token/resubscribe", m.PublicIPRateLimitMiddleware(), h.UnsubscribeUndo)

	// Public invitation preview for the /invite landing page. Unauthenticated:
	// the secret token in the query is the capability.
	r.GET("/invitations/lookup", middleware.QueryValidation(), m.PublicIPRateLimitMiddleware(), h.PreviewInvitation)

	// On-demand TLS gate for the reverse proxy in front of this instance
	// (Caddy's `ask`). Unauthenticated because the proxy has no credential to
	// present and the answer is already public: the CNAME that makes a
	// hostname interesting points here in public DNS.
	r.GET("/tls/authorize", h.AuthorizeTLSDomain)

	if h.PartnerProgram != nil {
		r.POST("/partner-click", m.PartnerClickRateLimitMiddleware(), h.PartnerClick)
	}

	// PostHog reverse proxy. Content blockers drop requests to posthog.com, so
	// the frontends are pointed here and this forwards them. Public by
	// necessity: it serves the browser before anyone has signed in. Only
	// registered on an instance that uses PostHog, so a self-host that never
	// configured it answers 404 instead of relaying to posthog.com.
	if h.PostHogProxyEnabled {
		r.Any("/ingest/*path", m.PublicIPRateLimitMiddleware(), h.PostHogProxy)
	}

	// Internal backend-to-backend endpoints, in two groups by caller.
	//
	// The node group is everything only a fleet node (worker or consumer)
	// calls. It takes NODE_BROKER_TOKEN, which falls back to
	// INTERNAL_API_TOKEN, so the internet-facing tracking and forms services
	// never need a credential that opens a key or enrols a node.
	broker := r.Group("/api/v1/internal")
	broker.Use(m.NodeBrokerAuthMiddleware())
	node := r.Group("/api/v1/internal")
	node.Use(m.NodeAuthMiddleware())
	{
		// Opens a sealed data key for a node running KMS_PROVIDER=brokered, so
		// a machine you own needs no cloud credential of its own.
		broker.POST("/dek/decrypt", h.InternalDecryptDEK)

		// Signs one blob operation for a node running BLOB_PROVIDER=brokered.
		// The node then transfers directly against the object store, so bodies
		// and attachments never pass through here.
		broker.POST("/blobs/presign", h.InternalPresignBlob)

		// Mints a live provider access token for a mailbox Warmbly Cloud
		// manages, which is worth more than any record the rest of the
		// internal API moves.
		broker.GET("/cloud-link/token/:id", h.InternalCloudLinkToken)

		// The env an enrolled node should have, pulled by its host updater.
		broker.GET("/fleet/node-env", h.InternalFleetNodeEnv)

		node.GET("/dek/:orgID", h.InternalGetDEK)
		node.PUT("/dek/:orgID", h.InternalPutDEK)
		// No DELETE: a lost DEK is unrecoverable, so nothing holding this token may remove one.

		// Worker mailbox-sync messageId -> internal email map.
		node.GET("/email-message-map", h.InternalGetEmailMessageMap)
		node.POST("/email-message-map/lookup", h.InternalLookupEmailMessageMaps)
		node.PUT("/email-message-map", h.InternalPutEmailMessageMap)
		node.POST("/email-message-map/arrival", h.InternalAdmitEmailArrival)
		node.POST("/email-message-map/arrival/body", h.InternalAdmitEmailArrivalWithBody)
		node.POST("/email-message-map/retire-body", h.InternalRetireWarmupBody)
		node.DELETE("/email-message-map", h.InternalDeleteEmailMessageMap)

		// Sync governor priority lane: "is this new message a reply to
		// something the mailbox sent?" (tasks, message map, unibox threads).
		node.GET("/sync/own-conversation", h.InternalSyncOwnConversation)

		// Expunge reconciliation: what the platform still holds for one IMAP
		// folder, so the worker can drop the rows the server no longer reports.
		node.GET("/sync/folder-messages", h.InternalSyncFolderMessages)

		// Gmail folder reconciliation: the rows the platform believes Gmail
		// has in a folder, so the worker can report the ones that moved.
		node.GET("/sync/provider-folder-messages", h.InternalSyncProviderFolderMessages)
		node.GET("/sync/provider-messages", h.InternalSyncProviderMessages)

		// Worker runtime config.
		node.GET("/worker/config", h.InternalWorkerConfig)
		node.POST("/worker/warmup-dispatch", h.InternalWarmupDispatch)
		node.POST("/worker/warmup-actions", h.InternalWarmupActions)
		node.POST("/worker/warmup-actions/defer", h.InternalWarmupFilingDeferral)
		node.POST("/worker/diagnostic-auth", h.InternalDiagnosticAuth)
		// Keeps a refreshed token, sealed by the worker, while the event bus cannot take it.
		node.POST("/worker/grant-recovery", h.InternalParkGrant)
	}

	// The role-agnostic node heartbeat. A node still sending INTERNAL_API_TOKEN
	// is told its version and nothing else, so it can always update itself.
	heartbeat := r.Group("/api/v1/internal")
	heartbeat.Use(m.NodeHeartbeatAuthMiddleware())
	heartbeat.POST("/fleet/heartbeat", h.FleetHeartbeat)
	// This route authenticates an enrollment-issued, node-bound log credential, never a shared broker token.
	r.POST("/api/v1/internal/fleet/nodes/:id/logs", h.InternalNodeLogs)

	// The edge group is what the tracking and forms services call, on
	// INTERNAL_API_TOKEN.
	internal := r.Group("/api/v1/internal")
	internal.Use(m.InternalAuthMiddleware())
	{
		// Click-link tickets: the tracking service resolves /c/<id> redirects
		// here instead of touching Postgres (read-only, heavily cached there).
		internal.GET("/tracked-links/:id", h.InternalGetTrackedLink)

		// Sending-domain redirects: the tracking service asks where a verified
		// bare domain it was reached on should send visitors.
		internal.GET("/domain-redirects/:host", h.InternalGetDomainRedirect)

		// Website page views: the tracking service forwards each counted hit
		// here after its own rate limiting and filtering. Enrichment (user
		// agent, IP location) and storage happen on this side.
		internal.POST("/page-hits", h.InternalIngestPageHit)

		// Hosted forms: the forms service (cmd/forms) resolves published
		// forms, forwards deduped funnel events and visitor submissions
		// here; the answers-to-contact pipeline runs on this side.
		internal.GET("/forms/:publicID", h.InternalGetPublicForm)
		internal.POST("/forms/:publicID/events", h.InternalRecordFormEvent)
		internal.POST("/forms/:publicID/submissions", h.InternalSubmitForm)
	}

	// The portal group is what the portal service (portal/worker) calls for its client pages, on
	// PORTAL_EDGE_TOKEN, which opens these routes and nothing else.
	portal := r.Group("/api/v1/internal")
	portal.Use(m.PortalEdgeAuthMiddleware())
	{
		// Agency portal domains: whether a host is one, and whose.
		portal.GET("/portals/:host", h.InternalGetPortal)

		// Shared client reports, rendered at /r/<token>.
		portal.GET("/reports/:token", h.InternalGetClientReport)

		// Client connect links: resolve a link and forward a client's sign-in
		// start or server details; the token rides in the body.
		portal.POST("/connect-links/lookup", h.InternalLookupConnectLink)
		portal.POST("/connect-links/oauth/start", h.InternalStartConnectOAuth)
		portal.POST("/connect-links/oauth/result", h.InternalConnectOAuthResult)
		portal.POST("/connect-links/smtp-imap", h.InternalConnectSMTPIMAP)
		portal.POST("/connect-links/vendor/mailboxes", h.InternalConnectVendorMailboxes)
		portal.POST("/connect-links/vendor/import", h.InternalConnectVendorImport)
	}

	corsConfig := cors.Config{
		AllowMethods: []string{"POST", "GET", "PUT", "PATCH", "OPTIONS", "DELETE"},
		AllowHeaders: []string{
			"Origin",
			"Content-Type",
			"Authorization",
			"Idempotency-Key",
			"X-Request-Id",
		},
		ExposeHeaders: []string{
			"Content-Length",
			"X-Request-Id",
			"X-RateLimit-Limit",
			"X-RateLimit-Remaining",
			"X-RateLimit-Policy",
			"Retry-After",
			"API-Version",
			"Deprecation",
			"Sunset",
			"Link",
			"Warning",
		},
		MaxAge: 12 * time.Hour,
	}
	switch {
	case len(allowedOrigins) == 0 && ginMode != gin.ReleaseMode:
		corsConfig.AllowOrigins = []string{
			"http://localhost:3000",
			"http://127.0.0.1:3000",
			"http://localhost:4173",
			"http://127.0.0.1:4173",
			"http://localhost:5173",
			"http://127.0.0.1:5173",
			"http://localhost:5174",
			"http://127.0.0.1:5174",
		}
		corsConfig.AllowCredentials = true
	case len(allowedOrigins) == 1 && allowedOrigins[0] == "*":
		corsConfig.AllowAllOrigins = true
		corsConfig.AllowCredentials = false
	default:
		corsConfig.AllowOrigins = allowedOrigins
		corsConfig.AllowCredentials = true
	}

	// In non-production builds, also accept the loopback / LAN / Tailscale
	// origins a developer might serve the dashboards from (e.g. reaching the API
	// over a Tailscale IP from another device) without enumerating every
	// host:port. AllowOriginFunc is only consulted when the explicit AllowOrigins
	// list above doesn't already match, and the middleware reflects the specific
	// origin back, so AllowCredentials keeps working. Release mode never sets it
	// and stays restricted to the explicit allowlist.
	if ginMode != gin.ReleaseMode && !corsConfig.AllowAllOrigins {
		corsConfig.AllowOriginFunc = devOriginAllowed
	}
	// A verified agency portal domain serves the dashboard too; nothing else is added.
	if !corsConfig.AllowAllOrigins {
		corsConfig.AllowOriginWithContextFunc = portalOriginAllowed
	}

	r.Use(cors.New(corsConfig))
	r.Use(middleware.DashboardOriginMiddleware())
	r.Use(middleware.QueryValidation())

	// Limit request body size to 10MB to prevent OOM. The contact file uploads
	// apply their own, larger cap in the handler before reading; an attachment
	// upload gets room for one file at the attachment cap plus its form framing.
	r.Use(func(c *gin.Context) {
		if limit := requestBodyLimit(c.Request); limit > 0 {
			c.Request.Body = http.MaxBytesReader(c.Writer, c.Request.Body, limit)
		}
		c.Next()
	})

	// The entire customer-facing API surface (auth + the API-key-capable and
	// session-only routes) lives under a single versioned prefix, /v1. There is
	// no unversioned alias: a breaking change ships as /v2. Truly public routes
	// (health, signed webhooks, OAuth bouncers, worker enroll, the internal API,
	// and /admin) are NOT versioned and stay at their bare paths.
	v1 := r.Group("/v1")
	v1.GET("/campaign-attachments/download/:token", m.PublicIPRateLimitMiddleware(), h.DownloadCampaignAttachment)
	v1.GET("/realtime/socket/websocket", m.PublicIPRateLimitMiddleware(), h.ProxyWebsocket)
	v1.POST("/dashboard-image/public", m.PublicIPRateLimitMiddleware(), h.PublicDashboardImage)
	v1.POST("/dashboard-image", m.AuthMiddleware(), m.RateLimitMiddleware(models.RateLimitRead), h.DashboardImage)

	// Public invitation preview for the /invite landing page. Unauthenticated:
	// the invite token in the query is the capability. Registered on /v1 (the
	// versioned client baseURL) outside any auth group; the bare alias at the top
	// of this file stays for non-versioned callers.
	v1.GET("/invitations/lookup", m.PublicIPRateLimitMiddleware(), h.PreviewInvitation)

	// GraphKit's store webhook: no session; every delivery is verified against
	// the configured webhook secret (or the previous one) before it is read.
	v1.POST("/webhooks/graphkit", h.GraphKitWebhook)
	v1.GET("/emails/vendors/graphkit/link/proof/:digest", m.PublicIPRateLimitMiddleware(), h.GraphKitVendorLinkProof)
	// The development simulator's stand-in for GraphKit's link page; not found anywhere else.
	v1.GET("/social/sandbox/link/:session", m.PublicIPRateLimitMiddleware(), h.SocialSandboxLink)
	v1.POST("/social/sandbox/link/:session", m.PublicIPRateLimitMiddleware(), h.SocialSandboxLink)
	v1.GET("/emails/vendors/graphkit/sandbox/link/:session", m.PublicIPRateLimitMiddleware(), h.GraphKitVendorSandboxLink)
	v1.POST("/emails/vendors/graphkit/sandbox/link/:session", m.PublicIPRateLimitMiddleware(), h.GraphKitVendorSandboxLink)

	// The branded dashboard on a verified agency portal domain: its brand, and the challenge its sign-in embeds.
	v1.GET("/auth/portal", m.PublicIPRateLimitMiddleware(), h.PortalInfo)
	v1.GET("/auth/captcha-frame", m.PublicIPRateLimitMiddleware(), h.CaptchaFrame)

	// Pool link handshake for self-hosted instances: unauthenticated by
	// nature (the instance has no token yet), so it shares the per-IP budget.
	poolLinkPublic := v1.Group("/pool-link")
	poolLinkPublic.Use(m.AuthIPRateLimitMiddleware())
	{
		poolLinkPublic.POST("/codes", h.PoolLinkStart)
		poolLinkPublic.POST("/poll", h.PoolLinkPoll)
	}

	// `warmbly auth login`. Unauthenticated by nature (the CLI has no key yet),
	// so it is throttled per source IP, but on its OWN budget: one sign-in
	// polls around 200 times, which would exhaust the auth allowance and then
	// lock the same address out of the browser login for the rest of the
	// window.
	cliAuthPublic := v1.Group("/auth/cli")
	cliAuthPublic.Use(m.CLIAuthIPRateLimitMiddleware())
	{
		cliAuthPublic.POST("/code", h.CLIAuthStart)
		cliAuthPublic.POST("/admin/code", h.AdminDeviceStart)
		cliAuthPublic.POST("/admin/poll", h.AdminDevicePoll)
		cliAuthPublic.POST("/poll", h.CLIAuthPoll)
	}

	// An agent has no captcha to solve, so what it may start is bounded here per
	// source IP, on a budget the browser's sign-in does not share.
	v1.POST("/auth/agent/start", m.AgentSignInIPRateLimitMiddleware(), h.AgentSignInStart)

	// Minting a discoverable-login challenge is page furniture, not an attempt
	// at anything: the sign-in screen asks for one on load, before the person
	// has typed. It gets its own per-IP budget so opening that page repeatedly
	// cannot spend the allowance password sign-in, registration and reset all
	// draw on. Finishing the ceremony is an attempt and stays on /auth below.
	// The native app's App Attest handshake: a single-use challenge, and the
	// once-per-install key registration that Apple's attestation authorises.
	appAttestPublic := v1.Group("/auth/app-attest")
	appAttestPublic.Use(m.AppAttestIPRateLimitMiddleware())
	{
		appAttestPublic.POST("/challenge", h.AppAttestChallenge)
		appAttestPublic.POST("/keys", h.AppAttestRegisterKey)
	}

	passkeyPublic := v1.Group("/auth/passkey")
	passkeyPublic.Use(m.PasskeyChallengeIPRateLimitMiddleware())
	{
		passkeyPublic.POST("/login/begin", h.PasskeyLoginBegin)
	}

	auth := v1.Group("/auth")
	// Every unauthenticated auth route shares one per-IP budget, which bounds password guessing and its Argon2 cost.
	auth.Use(m.AuthIPRateLimitMiddleware())
	{
		// Public deployment capabilities. Deliberately outside the rate limiter
		// below is not an option (it is a GET the login screen makes first), so
		// it shares the budget with a generous allowance.
		auth.GET("/config", h.AuthConfig)

		// First-run claim. Public because there is no account to authenticate
		// as yet; the one-time token is the protection.
		auth.POST("/setup", h.SetupClaim)

		auth.POST("/login", h.LoginStart)
		auth.POST("/login/confirm", h.LoginConfirm)
		// An issued initial password is replaced here before the sign-in continues.
		auth.POST("/login/initial-password", h.LoginInitialPassword)
		// Email sign-in: one message with a link and a code, either of which finishes it.
		auth.POST("/email/start", h.EmailSignInStart)
		auth.POST("/email/verify", h.EmailSignInVerify)
		// Trying the emailed code is an attempt like any other, so it spends this budget.
		auth.POST("/agent/verify", h.AgentSignInVerify)
		auth.POST("/register", h.RegistrationStart)
		auth.POST("/register/confirm", h.RegistrationConfirm)
		auth.POST("/refresh", h.RefreshToken)
		auth.POST("/reset-password", h.ResetPasswordStart)
		auth.POST("/reset-password/session", h.ResetPasswordSession)
		auth.POST("/reset-password/confirm", h.ResetPasswordConfirm)

		// Passkey (WebAuthn) sign-in is discoverable/usernameless: a passkey
		// is already strong auth, so it's a single step with no email OTP.
		// Public on purpose — there's no account context until the assertion
		// resolves, and the challenge + signature are the protection. The
		// challenge half is minted above, on a budget of its own.
		auth.POST("/passkey/login/finish", h.PasskeyLoginFinish)

		// Native-app social sign-in: the app authenticates with Apple/Google
		// on device and exchanges the provider-signed ID token for a session.
		// Public like the passkey routes — the token signature is the
		// protection. /providers lets the one shipped app binary discover
		// what a hosted or self-hosted backend supports.
		auth.GET("/providers", h.AuthProviders)
		auth.POST("/apple", h.AppleTokenLogin)
		auth.POST("/google", h.GoogleTokenLogin)

		// Browser sign-in: begin hands the SPA an authorization URL, the
		// provider returns the browser to the callback, and the single-use
		// handoff code is exchanged for the session. Generic OIDC is the only
		// sign-in path with no dependency on outbound mail. Apple's callback
		// answers on both methods: any scope forces response_mode=form_post,
		// but a refusal can still arrive as a redirect.
		auth.POST("/oidc/begin", h.OIDCBegin)
		auth.GET("/oidc/callback", h.OIDCCallback)
		auth.POST("/google/begin", h.GoogleBegin)
		auth.GET("/google/callback", h.GoogleCallback)
		auth.POST("/apple/begin", h.AppleBegin)
		auth.POST("/apple/callback", h.AppleCallback)
		auth.GET("/apple/callback", h.AppleCallback)
		auth.POST("/sso/exchange", h.SSOExchange)
		// The name the exchange shipped under when OIDC was the only browser
		// flow, kept so a client written against it keeps working.
		auth.POST("/oidc/exchange", h.SSOExchange)
		// A federated sign-in whose address belongs to an existing password
		// account comes back link_required; this takes the password, attaches
		// the identity and issues the session.
		auth.POST("/sso/link", h.SSOLink)

		// 2FA login challenge (PUBLIC): exchanges a single-use pending token +
		// TOTP/recovery code for a real session. Rate-limited in the service
		// (no user context here, so RateLimitMiddleware would be a no-op).
		auth.POST("/2fa/verify", h.TwoFAVerifyLogin)

		// A portal whose agency signs clients in on the main address trades its one-time code here.
		auth.POST("/portal/exchange", h.PortalExchange)
		// A reseller's one-time login link is spent here for a session in the workspace it names.
		auth.POST("/partner/exchange", h.PartnerLoginExchange)
	}

	protectedAuth := auth.Group("")
	protectedAuth.Use(m.AuthMiddleware())
	{
		protectedAuth.POST("/logout", h.Logout)
		protectedAuth.POST("/logout-all", h.LogoutAll)

		// Self-service session management. Scoped to the authenticated user;
		// per-id revoke can never touch another user's session.
		protectedAuth.GET("/sessions", h.SessionsList)
		protectedAuth.DELETE("/sessions", h.SessionRevokeOthers)
		protectedAuth.DELETE("/sessions/:id", h.SessionRevoke)

		// The instance's version and whether an update exists, for the
		// dashboard's version pill. Any member may read it; applying an update
		// stays behind the admin permissions on /admin/instance/update.
		protectedAuth.GET("/instance", h.InstanceVersion)
		protectedAuth.GET("/me", h.GetUser)
		protectedAuth.PATCH("/me", h.UpdateUserProfile)
		protectedAuth.PATCH("/me/onboarding", h.CompleteOnboarding)
		protectedAuth.PUT("/me/product-tour", h.CompleteProductTour)
		protectedAuth.POST("/me/avatar", h.UploadUserAvatar)
		protectedAuth.DELETE("/me/avatar", h.DeleteUserAvatar)
		protectedAuth.POST("/me/password", h.RefusePartnerBound(), m.RateLimitMiddleware(models.RateLimitWrite), h.ChangePassword)
		// No Idempotency-Key: a repeat mails another single-use link on the capped reset budget.
		protectedAuth.POST("/me/password/link", h.RefusePartnerBound(), m.RateLimitMiddleware(models.RateLimitWrite), h.SendPasswordLink)
		// Removing a sign-in method changes who can get in. A repeat converges, so it takes no Idempotency-Key.
		protectedAuth.GET("/me/identities", h.LinkedIdentities)
		protectedAuth.DELETE("/me/identities/:provider", middleware.RequireFreshAuth(), m.RateLimitMiddleware(models.RateLimitWrite), h.UnlinkIdentity)
		// Undo-send window (user-scoped; current value rides /auth/me).
		protectedAuth.PUT("/me/send-preferences", h.UpdateSendPreferences)

		// Notification preferences + in-app feed (user-scoped, no org gate).
		protectedAuth.GET("/me/notification-preferences", h.GetNotificationPreferences)
		protectedAuth.PUT("/me/notification-preferences", h.UpdateNotificationPreferences)
		protectedAuth.GET("/me/notifications", h.ListNotifications)
		protectedAuth.PUT("/me/notifications", h.MarkAllNotificationsRead)
		protectedAuth.POST("/me/notifications/:id/read", h.MarkNotificationRead)

		// APNs device registration for mobile push (user-scoped).
		protectedAuth.POST("/me/device-tokens", h.RegisterDeviceToken)
		protectedAuth.DELETE("/me/device-tokens/:token", h.DeleteDeviceToken)

		// 2FA enrollment + management (user-scoped, behind a live session).
		protectedAuth.GET("/2fa/status", h.TwoFAStatus)
		// Enrollment needs a fresh proof of identity; allowEnrollment checks it in the handler.
		protectedAuth.POST("/2fa/enroll/start", h.RefusePartnerBound(), h.TwoFAEnrollStart)
		protectedAuth.POST("/2fa/enroll/confirm", h.RefusePartnerBound(), h.TwoFAEnrollConfirm)
		protectedAuth.DELETE("/2fa", h.TwoFADisable)
		// No Idempotency-Key: the proof code is single-use, so a retry is refused rather than rotating twice.
		protectedAuth.POST("/2fa/recovery-codes", h.TwoFARegenerateRecoveryCodes)

		// Re-prove the account holder behind a live session. What the routes
		// marked RequireFreshAuth below are waiting for.
		protectedAuth.POST("/reauth", h.Reauth)
		// The other ways to confirm, each answering only for the account's
		// own passkeys and linked identities, and stamping only this session.
		protectedAuth.GET("/reauth/methods", h.ReauthMethods)
		protectedAuth.POST("/reauth/passkey/begin", h.ReauthPasskeyBegin)
		protectedAuth.POST("/reauth/passkey/finish", h.ReauthPasskeyFinish)
		protectedAuth.POST("/reauth/sso/begin", h.ReauthSSOBegin)
		protectedAuth.POST("/reauth/sso/finish", h.ReauthSSOFinish)
		protectedAuth.POST("/reauth/native/begin", h.ReauthNativeBegin)
		protectedAuth.POST("/reauth/native", h.ReauthNative)

		// Passkey enrollment + management require an authenticated session.
		//
		// Adding or removing a passkey changes who can get in, so it needs a fresh confirmation; listing and renaming do not.
		protectedAuth.POST("/passkey/register/begin", h.RefusePartnerBound(), middleware.RequireFreshAuth(), h.PasskeyRegisterBegin)
		protectedAuth.POST("/passkey/register/finish", h.RefusePartnerBound(), middleware.RequireFreshAuth(), h.PasskeyRegisterFinish)
		protectedAuth.GET("/passkey/credentials", h.PasskeyListCredentials)
		protectedAuth.PATCH("/passkey/credentials/:id", h.PasskeyRenameCredential)
		protectedAuth.DELETE("/passkey/credentials/:id", middleware.RequireFreshAuth(), h.PasskeyDeleteCredential)

		// The main address hands one verified portal a one-time sign-in code for this account.
		protectedAuth.POST("/portal/handoff", m.RateLimitMiddleware(models.RateLimitWrite), h.PortalHandoff)
	}

	// The full customer-facing API surface (the API-key-capable `protected`
	// routes and the session-only sensitive routes), mounted under the versioned
	// `base` (/v1). Every response also carries an API-Version header.
	mountPublicAPI := func(base *gin.RouterGroup) {
		// OAuth 2.1 token + revocation endpoints: public and client-authenticated
		// (client credentials arrive in the body or via HTTP Basic), so they sit
		// outside the JWT/API-key groups.
		base.POST("/oauth/token", h.OAuthToken)
		base.POST("/oauth/revoke", h.OAuthRevoke)
		// Dynamic Client Registration (RFC 7591): open + unauthenticated so MCP
		// clients self-register a public (PKCE) client. Per-IP rate-limited in the
		// service; grants no access on its own (consent is still required).
		base.POST("/oauth/register", h.OAuthRegisterClient)

		// JWT-only group: routes tied to a human session, never reachable via a
		// long-lived API key (billing, org governance, websocket bootstrap, and
		// the email onboarding flow that writes user-encrypted secrets).
		jwtOnly := base.Group("")
		jwtOnly.Use(m.AuthMiddleware(), m.ResourceScopeGate(), h.PartnerReadOnlyGate())

		// MCP discovers OAuth through RFC 9728. Each tool checks its own permission.
		mcpServer := base.Group("/mcp")
		mcpServer.Use(m.MCPAuthMiddleware(), m.ResourceScopeGate(), m.APIKeyUsageMiddleware(), m.RateLimitMiddleware(models.RateLimitWrite))
		mcpServer.POST("", h.MCPEndpoint)

		// API-accessible group: routes that accept either a JWT or an API key.
		// CombinedAuthMiddleware sets the same context keys for both; the usage
		// middleware records one log row per API-key request (JWT skipped).
		protected := base.Group("")
		// ResourceScopeGate holds a restricted member, and every key or app acting
		// for one, to the routes that filter to their grants.
		protected.Use(m.CombinedAuthMiddleware(), m.ResourceScopeGate(), h.PartnerReadOnlyGate(), m.APIKeyUsageMiddleware(), m.IdempotencyMiddleware(), h.ForgetUniboxOverviewOnWrite)
		{
			emails := protected.Group("/emails")
			emails.Use(m.RateLimitMiddleware(models.RateLimitWrite), middleware.UUIDParams("id"))
			{
				// The inbox names, filters and replies by mailbox, so inbox access lists them too, without their settings.
				emails.GET("", m.RequireOneAccess(
					middleware.AccessGrant{OrgPerm: models.PermViewCampaigns, APIPerm: models.APIPermReadEmails},
					middleware.AccessGrant{OrgPerm: models.PermAccessUnibox, APIPerm: models.APIPermReadUnibox}), h.EmailsSearch)
				// A managed workspace's per-mailbox enablement, read-only; its partner sets it.
				emails.GET("/partner", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), h.WorkspacePartnerMailboxes)
				emails.GET("/:id", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetEmail)
				emails.PATCH("/:id", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.UpdateEmail)
				// Bulk tag add/remove across many mailboxes (set semantics,
				// naturally idempotent). Static path beside /:id like /verify.
				emails.PATCH("/tags", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), h.BulkTagEmails)
				// Bulk remove, warmup and on/off for the mailboxes list; each id is held to the allowlist like /:id.
				emails.POST("/bulk/delete", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), h.BulkDeleteEmails)
				emails.POST("/bulk/warmup", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), h.BulkWarmupEmails)
				emails.POST("/bulk/status", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), h.BulkStatusEmails)
				emails.POST("/bulk/update", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), h.BulkUpdateEmails)
				// Partnership tools: connecting mailboxes with their credentials, sign-in links and the workspace's own OAuth apps.
				emails.POST("/connect/smtp-imap", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.ConnectMailboxSMTP)
				emails.POST("/connect/smtp-imap/bulk", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.ConnectMailboxSMTPBulk)
				emails.POST("/connect/oauth", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.ConnectMailboxGrant)
				emails.POST("/connect/oauth/bulk", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.ConnectMailboxGrantBulk)
				emails.POST("/connect/links", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.CreateMailboxConnectLink)
				emails.GET("/connect/links", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.ListMailboxConnectLinks)
				emails.GET("/connect/links/:id", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.GetMailboxConnectLink)
				emails.DELETE("/connect/links/:id", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.RevokeMailboxConnectLink)
				emails.GET("/oauth-apps", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.ListMailboxOAuthApps)
				emails.PUT("/oauth-apps/:provider", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.PutMailboxOAuthApp)
				emails.DELETE("/oauth-apps/:provider", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails), h.DeleteMailboxOAuthApp)
				// How many mailboxes the workspace holds and may hold, and why.
				emails.GET("/allowance", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermReadEmails), h.GetMailboxAllowance)
				// Client connect links: a client connects mailboxes into the workspace without an account.
				emails.POST("/client-links", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), h.CreateConnectLink)
				emails.GET("/client-links", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermReadEmails), h.ListConnectLinks)
				emails.GET("/client-links/:id/uses", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermReadEmails), h.ListConnectLinkUses)
				emails.POST("/client-links/:id/revoke", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), h.RevokeConnectLink)
				// Importing from a saved inbox vendor connection takes no credential: each password is read from the vendor.
				vendorImports := []gin.HandlerFunc{m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), h.RefuseMailboxLimitedKey()}
				emails.GET("/vendors", append(vendorImports, h.ListMailboxVendors)...)
				emails.GET("/vendors/:id/mailboxes", append(vendorImports, h.ListMailboxVendorMailboxes)...)
				emails.POST("/vendors/:id/import", append(vendorImports, h.ImportMailboxVendorMailboxes)...)
				emails.GET("/imports", append(vendorImports, h.ListMailboxImports)...)
				emails.GET("/imports/:id/rows", append(vendorImports, h.ListMailboxImportRows)...)
				emails.GET("/:id/track", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetEmailTrackingDomain)
				emails.PATCH("/:id/track", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.UpdateEmailTrackingDomain)
				emails.PATCH("/:id/direct-tracking", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.UpdateEmailDirectTracking)
				emails.PATCH("/:id/premium-pool", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.SetEmailPremiumPoolPreference)
				// Write-scoped like the auth-check refresh: persisting the
				// verdict is what routes real links through the custom host.
				emails.POST("/:id/track/verify", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.VerifyEmailTrackingDomain)
				emails.POST("/:id/warmup/start", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.StartWarmup)
				emails.POST("/:id/warmup/pause", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.PauseWarmup)
				emails.POST("/:id/warmup/resume", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.ResumeWarmup)
				emails.POST("/:id/warmup/stop", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.StopWarmup)
				// The owner's hold on campaign sending. Bodyless and idempotent, so no Idempotency-Key.
				emails.POST("/:id/hold", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.HoldEmail)
				emails.POST("/:id/release", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.ReleaseEmail)
				emails.POST("/:id/resume-sending", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.ResumeEmailSending)
				emails.GET("/:id/auth-check", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetEmailAuthCheck)
				// Write-scoped: recording the verdict is what lifts the cold-send
				// and warmup gate, so a read-only key must not reach it.
				emails.POST("/:id/auth-check", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.RefreshEmailAuthCheck)
				emails.GET("/:id/sync", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetEmailSync)
				emails.GET("/:id/signin", m.RequireOrganization(), m.RequireAccess(models.PermManageEmails, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetEmailSignin)
				emails.PUT("/:id/sync", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.UpdateEmailSync)
				emails.GET("/:id/certificates", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetEmailCertificates)
				// Which addresses the provider will let this mailbox send as,
				// and where its signature came from. The refresh is the only
				// half that calls the provider, and storing its answer is what
				// a send-as choice is validated against, so it is write-scoped.
				emails.GET("/:id/identity", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetEmailSendIdentity)
				emails.POST("/:id/identity/refresh", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.RefreshEmailSendIdentity)
				// Human sending behaviour: the ranges the mailbox rolls its
				// workday from, and the workday it rolled for today.
				emails.GET("/:id/behavior", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetEmailBehavior)
				emails.PUT("/:id/behavior", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.UpdateEmailBehavior)
				emails.GET("/:id/behavior/plan", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetEmailBehaviorPlan)
				emails.POST("/verify", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), h.VerifyEmail)
				emails.GET("/:id/warmup-filter-tag", m.RequireAccess(models.PermManageEmails, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetWarmupFilterTag)
				// PUT without a tag issues a new random one; a repeat with the same Idempotency-Key returns the first.
				emails.PUT("/:id/warmup-filter-tag", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.SetWarmupFilterTag)
				emails.DELETE("/:id/warmup-filter-tag", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.ClearWarmupFilterTag)
				emails.GET("/:id/warmup/ban-status", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), middleware.RequireEmailAccountParam("id"), h.GetWarmupBanStatus)
				emails.POST("/:id/warmup/appeal", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.SubmitWarmupAppeal)
				emails.DELETE("/:id", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.DeleteEmail)
				emails.POST("/:id/send", m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), middleware.RequireEmailAccountParam("id"), h.SendEmailFromAccount)
			}

			// Email onboarding is JWT-only — it writes user-encrypted refresh
			// tokens via the SPA popup flow and shouldn't be triggerable by an
			// API key with a long lifetime.
			onboardingEmails := jwtOnly.Group("/emails/onboarding")
			onboardingEmails.Use(m.RateLimitMiddleware(models.RateLimitWrite))
			{
				onboardingEmails.POST("/oauth/start", h.StartEmailOAuth)
				onboardingEmails.POST("/oauth/finish", h.FinishEmailOAuth)
				onboardingEmails.POST("/smtp-imap", h.ConnectEmailSMTPIMAP)
				// The CSV import: up to MailboxBulkBatchMax rows per call, answered
				// per row. Same bar as a single connect.
				onboardingEmails.POST("/smtp-imap/bulk", h.ConnectEmailSMTPIMAPBulk)
				// Reconnect flows for an existing mailbox whose credential the
				// provider invalidated (issue #274). They mutate an existing
				// org asset, so unlike first connect they sit behind the same
				// manage-emails bar as PATCH /emails/:id.
				onboardingEmails.POST("/oauth/reauth/:id", m.RequireOrganization(), m.RequirePermission(models.PermManageEmails), h.ReauthEmailOAuth)
				onboardingEmails.PUT("/smtp-imap/:id", m.RequireOrganization(), m.RequirePermission(models.PermManageEmails), h.UpdateEmailSMTPIMAP)
				// Both sign in with the stored password, so they sit with the reconnect flows.
				onboardingEmails.POST("/smtp-imap/:id/certificates/check", m.RequireOrganization(), m.RequirePermission(models.PermManageEmails), h.CheckEmailCertificates)
				onboardingEmails.POST("/smtp-imap/:id/certificates/confirm", m.RequireOrganization(), m.RequirePermission(models.PermManageEmails), h.ConfirmEmailCertificates)
				onboardingEmails.POST("/app-password/:id", m.RequireOrganization(), m.RequirePermission(models.PermManageEmails), h.SwitchEmailToAppPassword)
			}

			// Mailbox imports and administrator grants, for a session, an API key or an OAuth app.
			// Anything that hands Warmbly a credential or connects mailboxes takes CONNECT_EMAILS;
			// they reach the whole workspace, so a key held to some mailboxes is refused.
			sourceRead := m.RequireAccess(models.PermManageEmails, models.APIPermReadEmails)
			sourceWrite := m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails)
			sourceConnect := m.RequireAccess(models.PermManageEmails, models.APIPermConnectEmails)
			mailboxImports := protected.Group("/emails/imports")
			mailboxImports.Use(m.RequireOrganization(), h.RefuseMailboxLimitedKey(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				mailboxImports.POST("/preview", sourceConnect, h.PreviewMailboxImport)
				mailboxImports.POST("", sourceConnect, h.CreateMailboxImport)
				mailboxImports.GET("/:id", sourceRead, h.GetMailboxImport)
				mailboxImports.PATCH("/:id/rows/:line", sourceConnect, h.FixMailboxImportRow)
				mailboxImports.POST("/:id/retry", sourceWrite, h.RetryMailboxImport)
				mailboxImports.POST("/:id/cancel", sourceWrite, h.CancelMailboxImport)
				mailboxImports.POST("/:id/dismiss", sourceWrite, h.DismissMailboxImport)
			}
			// The failed rows file repeats every uploaded column, passwords included.
			jwtOnly.GET("/emails/imports/:id/failed.csv", m.RequireOrganization(), m.RequirePermission(models.PermManageEmails),
				m.RateLimitMiddleware(models.RateLimitWrite), h.DownloadMailboxImportFailures)

			// Administrator grants over whole Google Workspace domains and Microsoft 365 tenants.
			// A grant reaches a whole domain's mail, so recording, removing and using one needs a
			// recent sign-in from a session.
			mailboxGrants := protected.Group("/emails/grants")
			mailboxGrants.Use(m.RequireOrganization(), h.RefuseMailboxLimitedKey(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				mailboxGrants.GET("/config", sourceRead, h.GetMailboxGrantConfig)
				mailboxGrants.GET("", sourceRead, h.ListMailboxGrants)
				mailboxGrants.GET("/migration", sourceRead, h.GetSigninMigration)
				mailboxGrants.POST("/google/start", sourceConnect, h.RefuseOnPartnership, h.StartGoogleMailboxGrant)
				mailboxGrants.POST("/google/finish", sourceConnect, middleware.RequireFreshAuth(), h.FinishGoogleMailboxGrant)
				mailboxGrants.POST("/microsoft/consent-links", sourceConnect, h.RefuseOnPartnership, h.CreateMicrosoftConsentLink)
				mailboxGrants.GET("/:id", sourceRead, h.GetMailboxGrant)
				mailboxGrants.POST("/:id/check", sourceWrite, h.CheckMailboxGrant)
				mailboxGrants.DELETE("/:id", sourceWrite, middleware.RequireFreshAuth(), h.DeleteMailboxGrant)
				mailboxGrants.GET("/:id/users", sourceRead, h.ListMailboxGrantUsers)
				mailboxGrants.POST("/:id/connect", sourceConnect, middleware.RequireFreshAuth(), h.RefuseOnPartnership, h.ConnectMailboxGrantUsers)
			}
			// The dashboard's consent lands back on the dashboard, which finishes it with the code.
			mailboxGrantsSession := jwtOnly.Group("/emails/grants")
			mailboxGrantsSession.Use(m.RequireOrganization(), m.RequirePermission(models.PermManageEmails), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				mailboxGrantsSession.POST("/microsoft/start", h.RefuseOnPartnership, h.StartMicrosoftMailboxGrant)
				mailboxGrantsSession.POST("/microsoft/finish", middleware.RequireFreshAuth(), h.FinishMicrosoftMailboxGrant)
			}

			// Domains and mailboxes bought through the instance's GraphKit account, for a
			// session, an API key or an OAuth app. Reads take READ_STORE; changes take
			// MANAGE_STORE. Anything that charges or changes what is charged also holds
			// the member to manage_billing, and a session to a fresh sign-in.
			// The protected group already applies Idempotency-Key to every write.
			storeRoutes := protected.Group("/store")
			storeRoutes.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite), middleware.UUIDParams("id"))
			{
				read := m.RequireAccess(models.PermManageEmails, models.APIPermReadStore)
				manage := m.RequireAccess(models.PermManageEmails, models.APIPermManageStore)
				billing := m.RequireAccess(models.PermManageBilling, models.APIPermManageStore)
				storeRoutes.GET("/status", read, h.GetStoreStatus)
				storeRoutes.GET("/domains/search", read, h.SearchStoreDomains)
				storeRoutes.PUT("/registrant", manage, billing, h.PutStoreRegistrant)
				storeRoutes.POST("/quotes", manage, h.CreateStoreQuote)
				storeRoutes.POST("/orders", manage, billing, middleware.RequireFreshAuth(), h.CreateStoreOrder)
				storeRoutes.GET("/orders", read, h.ListStoreOrders)
				storeRoutes.GET("/orders/:id", read, h.GetStoreOrder)
				storeRoutes.GET("/domains", read, h.ListStoreDomains)
				storeRoutes.GET("/domains/:id", read, h.GetStoreDomain)
				// auto_renew is checked for manage_billing and, for a session, a fresh sign-in inside the handler.
				storeRoutes.PATCH("/domains/:id", manage, h.PatchStoreDomain)
				storeRoutes.POST("/domains/:id/renew", manage, billing, middleware.RequireFreshAuth(), h.RenewStoreDomain)
				// Domains registered elsewhere, and DNS records on any store domain. Nothing here is charged.
				storeRoutes.POST("/domains/connect", manage, h.ConnectStoreDomain)
				storeRoutes.GET("/domains/lookup", manage, h.LookupStoreDomain)
				storeRoutes.POST("/domains/:id/connection", manage, h.ChangeStoreDomainConnection)
				// The workspace's Cloudflare accounts, where Warmbly writes a connected domain's records itself.
				storeRoutes.GET("/cloudflare-accounts", manage, h.ListStoreCloudflareAccounts)
				storeRoutes.POST("/cloudflare-accounts", manage, h.ConnectStoreCloudflareAccount)
				storeRoutes.POST("/cloudflare-accounts/sign-in", manage, h.StartStoreCloudflareSignIn)
				storeRoutes.DELETE("/cloudflare-accounts/:id", manage, h.DisconnectStoreCloudflareAccount)
				storeRoutes.POST("/domains/:id/connection/check", manage, h.CheckStoreDomainConnection)
				storeRoutes.POST("/domains/:id/connection/regenerate", manage, h.RegenerateStoreDomainConnection)
				storeRoutes.DELETE("/domains/:id", manage, h.RemoveStoreDomain)
				storeRoutes.POST("/domains/:id/dns", manage, h.AddStoreDNSRecord)
				storeRoutes.PATCH("/domains/:id/dns/:record_id", manage, h.UpdateStoreDNSRecord)
				storeRoutes.DELETE("/domains/:id/dns/:record_id", manage, h.DeleteStoreDNSRecord)
				storeRoutes.POST("/domains/:id/dns/check", read, h.CheckStoreDNS)
				// The Microsoft 365 administrator's approval link for a purchased domain; nothing changes until they approve.
				storeRoutes.POST("/domains/:id/microsoft-consent", manage, h.StartStoreMicrosoftConsent)
				storeRoutes.GET("/mailboxes", read, h.ListStoreMailboxes)
				storeRoutes.PATCH("/mailboxes/:id", manage, h.PatchStoreMailbox)
				// Profile photos: uploaded once (or copied from the caller's own), then named by an order line or a mailbox.
				storeRoutes.POST("/photos", manage, h.UploadStorePhoto)
				storeRoutes.GET("/photos/:id", read, h.GetStorePhoto)
				storeRoutes.PUT("/mailboxes/:id/photo", manage, h.SetStoreMailboxPhoto)
				storeRoutes.DELETE("/mailboxes/:id", manage, billing, middleware.RequireFreshAuth(), h.CancelStoreMailbox)
				storeRoutes.POST("/mailboxes/:id/resume", manage, billing, middleware.RequireFreshAuth(), h.ResumeStoreMailbox)
			}
			// Transfer-out and sign-in answer with a secret shown once, so they take no Idempotency-Key and no copy of
			// the answer is stored; repeating either returns the same secret again and charges nothing.
			storeSecrets := base.Group("/store")
			storeSecrets.Use(m.CombinedAuthMiddleware(), m.ResourceScopeGate(), h.PartnerReadOnlyGate(), m.APIKeyUsageMiddleware(),
				m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite), middleware.UUIDParams("id"))
			{
				manage := m.RequireAccess(models.PermManageEmails, models.APIPermManageStore)
				storeSecrets.POST("/domains/:id/transfer-out", manage, m.RequireAccess(models.PermManageBilling, models.APIPermManageStore), middleware.RequireFreshAuth(), h.TransferOutStoreDomain)
				// The admin mailbox's sign-in opens the whole Workspace or tenant, so a session needs a fresh sign-in.
				storeSecrets.POST("/mailboxes/:id/sign-in", manage, middleware.RequireFreshAuth(), h.StoreMailboxSignIn)
			}

			protected.GET("/graphkit/connection", m.RequireOrganization(), h.RefuseMailboxLimitedKey(), m.RateLimitMiddleware(models.RateLimitRead),
				m.RequireAnyAccess(models.APIPermGraphKit, models.PermUseIntegrations, models.PermManageEmails), h.GraphKitConnection)
			// Keep the reciprocal credentials out of the replay cache.
			graphKitGrant := base.Group("/graphkit", m.CombinedAuthMiddleware(), m.ResourceScopeGate(), h.PartnerReadOnlyGate(), m.APIKeyUsageMiddleware(),
				m.RequireOrganization(), h.RefuseMailboxLimitedKey(), m.RateLimitMiddleware(models.RateLimitWrite),
				m.RequireAccess(models.PermManageBilling, models.APIPermManageSocial), m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails),
				m.RequireAccess(models.PermUseIntegrations, models.APIPermIntegrations))
			graphKitGrant.GET("/workspace", h.GraphKitWorkspace)
			graphKitGrant.PUT("/workspace", h.GraphKitWorkspace)
			graphKitSocial := jwtOnly.Group("/graphkit/social-link", m.RequireOrganization(), m.RequirePermission(models.PermManageEmails),
				m.RequirePermission(models.PermManageBilling), m.RateLimitMiddleware(models.RateLimitWrite))
			graphKitSocial.POST("", h.GraphKitSocialLink)
			graphKitSocial.POST("/complete", h.CompleteGraphKitSocialLink)

			// Social accounts, LinkedIn lead search and conversations. Reads take
			// READ_SOCIAL and writes MANAGE_SOCIAL; anything that charges or removes a seat also holds the
			// member to manage_billing, and a session to a fresh sign-in.
			socialRoutes := protected.Group("/social")
			socialRoutes.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite), middleware.UUIDParams("id"))
			{
				read := m.RequireAccess(models.PermManageEmails, models.APIPermReadSocial)
				manage := m.RequireAccess(models.PermManageEmails, models.APIPermManageSocial)
				billing := m.RequireAccess(models.PermManageBilling, models.APIPermManageSocial)
				search := m.RequireAccess(models.PermViewContacts, models.APIPermReadSocial)
				saved := m.RequireAccess(models.PermViewContacts, models.APIPermManageSocial)
				importer := m.RequireAccess(models.PermManageContacts, models.APIPermManageSocial)
				inbox := m.RequireAccess(models.PermAccessUnibox, models.APIPermReadSocial)
				reply := m.RequireAccess(models.PermAccessUnibox, models.APIPermManageSocial)
				voice := m.RequireAccess(models.PermManageCampaigns, models.APIPermManageSocial)
				socialRoutes.GET("/status", read, h.GetSocialStatus)
				socialRoutes.GET("/channels", read, h.GetSocialChannels)
				// Recordings for voice-note steps; an upload is keyed at GraphKit, a delete is naturally idempotent.
				socialRoutes.POST("/audio", voice, h.UploadSocialAudio)
				socialRoutes.DELETE("/audio/:audio_id", voice, h.DeleteSocialAudio)
				socialRoutes.POST("/link", manage, billing, h.StartSocialLink)
				socialRoutes.POST("/link/:session/complete", manage, billing, h.CompleteSocialLink)
				socialRoutes.DELETE("/link", manage, billing, h.UnlinkSocial)
				socialRoutes.GET("/connect-quote", read, h.GetSocialConnectQuote)
				socialRoutes.POST("/connections", manage, billing, middleware.RequireFreshAuth(), h.CreateSocialConnection)
				socialRoutes.GET("/connections/:session", read, h.GetSocialConnection)
				socialRoutes.POST("/connections/:session/method", manage, h.SocialConnectionMethod)
				socialRoutes.POST("/connections/:session/resend", manage, h.SocialConnectionResend)
				socialRoutes.DELETE("/connections/:session", manage, h.CancelSocialConnection)
				socialRoutes.GET("/accounts", read, h.ListSocialAccounts)
				socialRoutes.GET("/accounts/:id", read, h.GetSocialAccount)
				socialRoutes.GET("/accounts/:id/capacity", read, m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetSocialCapacity)
				socialRoutes.PATCH("/accounts/:id", manage, h.PatchSocialAccount)
				socialRoutes.POST("/accounts/:id/pause", manage, h.SocialAccountAction("pause"))
				socialRoutes.POST("/accounts/:id/resume", manage, h.SocialAccountAction("resume"))
				socialRoutes.POST("/accounts/:id/resume-invites", manage, h.SocialAccountAction("resume-invites"))
				socialRoutes.POST("/accounts/:id/resync", manage, h.SocialAccountAction("resync"))
				socialRoutes.DELETE("/accounts/:id", manage, billing, middleware.RequireFreshAuth(), h.RemoveSocialAccount)
				socialRoutes.GET("/search/catalog", search, h.SocialSearchCatalog)
				socialRoutes.POST("/search", search, h.SocialSearch)
				socialRoutes.GET("/search/typeahead", search, h.SocialTypeahead)
				socialRoutes.POST("/search/parse-url", search, h.SocialParseURL)
				// The search builder is charged to the AI balance at GraphKit's cost.
				socialRoutes.POST("/search/ai", search, h.SocialSearchAI)
				socialRoutes.POST("/search/import", importer, h.SocialSearchImport)
				socialRoutes.GET("/imports/:id", search, h.GetSocialImport)
				socialRoutes.GET("/contacts/:contact_id/activity", search, h.GetSocialContactActivity)
				socialRoutes.GET("/saved-searches", search, h.ListSocialSavedSearches)
				socialRoutes.POST("/saved-searches", saved, h.CreateSocialSavedSearch)
				socialRoutes.PATCH("/saved-searches/:id", saved, h.PatchSocialSavedSearch)
				socialRoutes.DELETE("/saved-searches/:id", saved, h.DeleteSocialSavedSearch)
				socialRoutes.GET("/profiles", search, h.GetSocialProfile)
				socialRoutes.GET("/conversations", inbox, h.ListSocialConversations)
				socialRoutes.GET("/conversations/:id", inbox, h.GetSocialConversation)
				socialRoutes.GET("/conversations/:id/messages", inbox, h.ListSocialMessages)
				socialRoutes.POST("/conversations/:id/messages", reply, h.SendSocialMessage)
				socialRoutes.POST("/conversations/:id/read", inbox, h.MarkSocialConversationRead)
			}
			// A social sign-in and a checkpoint code go to GraphKit once, so no hash of them is kept for replay.
			socialSecrets := base.Group("/social")
			socialSecrets.Use(m.CombinedAuthMiddleware(), m.ResourceScopeGate(), h.PartnerReadOnlyGate(), m.APIKeyUsageMiddleware(),
				m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				manage := m.RequireAccess(models.PermManageEmails, models.APIPermManageSocial)
				socialSecrets.POST("/connections/:session/sign-in", manage, h.SocialConnectionSignIn)
				socialSecrets.POST("/connections/:session/answer", manage, h.SocialConnectionAnswer)
			}

			// Sending domains: tracking host per domain and the bare-domain redirect. A setting
			// covers every mailbox on the domain, so a key held to some mailboxes is refused.
			sendingDomains := protected.Group("/emails/domains")
			sendingDomains.Use(m.RequireOrganization(), h.RefuseMailboxLimitedKey(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				sendingDomains.GET("", sourceRead, h.ListSendingDomains)
				sendingDomains.POST("/bulk", sourceWrite, h.BulkDomainSetup)
				sendingDomains.GET("/:domain/tracking-suggestion", sourceRead, h.GetTrackingSuggestion)
				sendingDomains.PUT("/:domain/tracking", sourceWrite, h.SetDomainTracking)
				sendingDomains.PUT("/:domain/redirect", sourceWrite, h.SetDomainRedirect)
				sendingDomains.POST("/:domain/redirect/verify", sourceWrite, h.VerifyDomainRedirect)
				sendingDomains.POST("/:domain/redirect/website", sourceWrite, h.VerifyRedirectWebsite)
				sendingDomains.DELETE("/:domain/redirect", sourceWrite, h.DeleteDomainRedirect)
				sendingDomains.PUT("/:domain/vendor-forwarding", sourceWrite, h.SetDomainVendorForwarding)
				sendingDomains.POST("/:domain/vendor-tracking", sourceWrite, h.SetDomainVendorTracking)
			}

			// Inbox vendor accounts (InboxKit, Zapmail, ...) the workspace imports from. Saving a
			// vendor key is handing Warmbly a credential, so it takes CONNECT_EMAILS.
			mailboxVendors := protected.Group("/emails/vendors")
			mailboxVendors.Use(m.RequireOrganization(), h.RefuseMailboxLimitedKey(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				mailboxVendors.GET("/catalog", sourceRead, h.ListMailboxVendorCatalog)
				mailboxVendors.POST("", sourceConnect, h.CreateMailboxVendor)
				mailboxVendors.POST("/graphkit/link/prepare", sourceWrite, h.PrepareGraphKitVendorLink)
				mailboxVendors.POST("/graphkit/link/complete", sourceWrite, h.CompleteGraphKitVendorLink)
				mailboxVendors.PUT("/:id/auto-add", sourceWrite, h.SetMailboxVendorAutoAdd)
				mailboxVendors.PATCH("/:id", sourceConnect, h.UpdateMailboxVendor)
				mailboxVendors.DELETE("/:id", sourceWrite, h.DeleteMailboxVendor)
				mailboxVendors.POST("/:id/reconnect", sourceWrite, h.ReconnectMailboxVendorMailboxes)
				mailboxVendors.GET("/:id/reconnect", sourceWrite, h.MailboxVendorReconnectStatus)
			}
			// Only the interactive flow returns a browser link.
			jwtOnly.POST("/emails/vendors/graphkit/link/account", m.RequireOrganization(), m.RequirePermission(models.PermManageEmails), m.RateLimitMiddleware(models.RateLimitWrite), h.StartGraphKitVendorAccount)
			jwtOnly.POST("/emails/vendors/graphkit/link", m.RequireOrganization(), m.RequirePermission(models.PermManageEmails), m.RateLimitMiddleware(models.RateLimitWrite), h.StartGraphKitVendorLink)

			// Integration OAuth handshake is JWT-only — it writes user-encrypted
			// provider tokens via the SPA popup flow, same as mailbox onboarding.
			// Connecting is a settings change, the same bar as POST /integrations/connections.
			integrationsOAuth := jwtOnly.Group("/integrations/oauth")
			integrationsOAuth.Use(m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				integrationsOAuth.POST("/start", h.StartIntegrationOAuth)
				integrationsOAuth.POST("/finish", h.FinishIntegrationOAuth)
				integrationsOAuth.POST("/reauth/:id", h.ReauthIntegration)
			}

			// Slack panel. Link preview and confirm carry no org: the link code
			// names it, and confirming requires membership of that org.
			slackPanel := jwtOnly.Group("/integrations/slack")
			slackPanel.Use(m.RateLimitMiddleware(models.RateLimitWrite))
			{
				slackRead := m.RequireAnyAccess(models.APIPermIntegrations, models.PermManageSettings, models.PermUseIntegrations)
				slackWrite := m.RequireAccess(models.PermManageSettings, models.APIPermIntegrations)
				slackPanel.GET("/status", m.RequireOrganization(), h.GetSlackStatus)
				slackPanel.GET("/channels", m.RequireOrganization(), slackRead, h.ListSlackChannels)
				slackPanel.PUT("/settings", m.RequireOrganization(), slackWrite, h.UpdateSlackSettings)
				slackPanel.GET("/link/:code", h.PreviewSlackLink)
				slackPanel.POST("/link", h.ConfirmSlackLink)
				slackPanel.POST("/link/verify", h.StartSlackLinkVerify)
				slackPanel.PATCH("/link", m.RequireOrganization(), h.UpdateMySlackLink)
				slackPanel.DELETE("/link", m.RequireOrganization(), h.DeleteMySlackLink)
				slackPanel.DELETE("/links/:id", m.RequireOrganization(), slackWrite, h.RemoveSlackLink)
			}

			// Template preview/validation (no campaign id; can't be a static sibling
			// of /campaigns/:id, so it lives one level up). Renders against a sample
			// contact — read-level access, no side effects.
			protected.POST("/campaign-template-preview", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.PreviewCampaignTemplate)

			// Status-bucket + folder counts for the campaigns browser (no
			// campaign id; can't be a static sibling of /campaigns/:id, so it
			// lives one level up).
			protected.GET("/campaigns-overview", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignsOverview)

			// Audience-versus-pool projection for the campaign wizard (no
			// campaign id yet). Read-level: it writes nothing.
			protected.POST("/campaigns-estimate", m.RateLimitMiddleware(models.RateLimitRead), m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.EstimateCampaign)

			campaigns := protected.Group("/campaigns")
			campaigns.Use(m.RateLimitMiddleware(models.RateLimitWrite), middleware.UUIDParams("id"), middleware.RequireCampaignParam("id"))
			{
				campaigns.GET("", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.SearchCampaigns)
				campaigns.POST("", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.CreateCampaign)
				campaigns.GET("/sender-capacity", m.RateLimitMiddleware(models.RateLimitRead), m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.SenderCapacity)
				campaigns.GET("/:id", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaign)
				campaigns.PATCH("/:id", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.UpdateCampaign)
				campaigns.DELETE("/:id", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.DeleteCampaign)
				campaigns.POST("/:id/duplicate", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.DuplicateCampaign)
				// Reads the source here; the handler and service check write rights in every destination.
				campaigns.POST("/:id/copy-to", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.CopyCampaignToWorkspaces)

				// Advanced campaign controls
				campaigns.GET("/:id/advanced", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignAdvancedSettings)
				campaigns.PATCH("/:id/advanced", m.RequireOrganization(), m.RequireAccess(models.PermManageSettings, models.APIPermWriteCampaigns), h.UpdateCampaignAdvancedSettings)
				campaigns.GET("/:id/ab-variants", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.ListCampaignABVariants)
				campaigns.POST("/:id/ab-variants", m.RequireOrganization(), m.RequireAccess(models.PermManageSettings, models.APIPermWriteCampaigns), h.CreateCampaignABVariant)
				campaigns.PATCH("/:id/ab-variants/:variantId", m.RequireOrganization(), m.RequireAccess(models.PermManageSettings, models.APIPermWriteCampaigns), h.UpdateCampaignABVariant)
				campaigns.DELETE("/:id/ab-variants/:variantId", m.RequireOrganization(), m.RequireAccess(models.PermManageSettings, models.APIPermWriteCampaigns), h.DeleteCampaignABVariant)
				campaigns.GET("/:id/attachments", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.ListCampaignAttachments)
				campaigns.POST("/:id/attachments", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.UploadCampaignAttachment)
				campaigns.DELETE("/:id/attachments/:attachmentId", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.DeleteCampaignAttachment)
				campaigns.POST("/:id/preflight", m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.RunCampaignPreflight)
				campaigns.GET("/:id/ab-analysis", m.RequireOrganization(), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.GetCampaignABAnalysis)
				// Where each opening step landed when the senders' warmup carried its copy.
				campaigns.GET("/:id/warmup-placement", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignWarmupPlacement)
				campaigns.POST("/:id/test-email", m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.SendTestEmail)
				// The campaign's scheduled placement test. PUT is a full-state
				// write, so a retry lands on the same monitor.
				campaigns.GET("/:id/placement-monitor", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetPlacementMonitor)
				campaigns.PUT("/:id/placement-monitor", m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.PutPlacementMonitor)
				campaigns.DELETE("/:id/placement-monitor", m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.DeletePlacementMonitor)

				// Campaign start/stop: starting takes the send permission, pausing either that or campaign management.
				// Bulk lifecycle: each campaign goes through the single route's checks and answers in its own row.
				campaigns.POST("/bulk/start", m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns|models.APIPermBulkCampaigns), h.BulkStartCampaigns)
				campaigns.POST("/bulk/stop", m.RequireOrganization(), m.RequireOneAccess(
					middleware.AccessGrant{OrgPerm: models.PermSendCampaigns, APIPerm: models.APIPermSendCampaigns | models.APIPermBulkCampaigns},
					middleware.AccessGrant{OrgPerm: models.PermManageCampaigns, APIPerm: models.APIPermWriteCampaigns | models.APIPermBulkCampaigns}), h.BulkStopCampaigns)
				campaigns.POST("/bulk/delete", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns|models.APIPermBulkCampaigns), h.BulkDeleteCampaigns)
				campaigns.POST("/:id/start", m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.StartCampaign)
				campaigns.POST("/:id/stop", m.RequireOrganization(), m.RequireOneAccess(
					middleware.AccessGrant{OrgPerm: models.PermSendCampaigns, APIPerm: models.APIPermSendCampaigns},
					middleware.AccessGrant{OrgPerm: models.PermManageCampaigns, APIPerm: models.APIPermWriteCampaigns}), h.StopCampaign)
				campaigns.GET("/:id/logs", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignLogs)
				// Today's sending plan: derived through the scheduler's gates on
				// every read, never stored.
				campaigns.GET("/:id/send-plan", m.RateLimitMiddleware(models.RateLimitRead), m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignSendPlan)
				campaigns.GET("/:id/lead-timezones", m.RateLimitMiddleware(models.RateLimitRead), m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignLeadTimezones)

				// Form performance for this campaign's recipients.
				campaigns.GET("/:id/forms", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignForms)

				// Explicit sender pool (rotation/weighting).
				campaigns.GET("/:id/senders", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.ListCampaignSenders)
				campaigns.PUT("/:id/senders", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.ReplaceCampaignSenders)

				// Linked segments: a live audience source; members are enrolled
				// as leads automatically. PUT replaces the set, so retries are
				// naturally safe.
				campaigns.GET("/:id/segments", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.ListCampaignSegments)
				campaigns.PUT("/:id/segments", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.SetCampaignSegments)
				// The social accounts that run the campaign's social steps.
				campaigns.GET("/:id/social-accounts", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignSocialAccounts)
				campaigns.PUT("/:id/social-accounts", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), m.RequireAccess(models.PermManageCampaigns, models.APIPermManageSocial), h.PutCampaignSocialAccounts)

				// Campaign-scoped tracking-domain verification.
				campaigns.POST("/:id/tracking-domain/verify", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.VerifyCampaignTrackingDomain)

				// Per-lead hold: park ONE contact's flow in THIS campaign
				// until a date (or until someone lifts it) without
				// unsubscribing them or removing them from the campaign. Both
				// writes state an absolute hold rather than a delta, so a
				// retry lands on the same state and needs no Idempotency-Key.
				campaigns.GET("/:id/leads/:contactId/hold", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignLeadHold)
				campaigns.POST("/:id/leads/:contactId/pause", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.PauseCampaignLead)
				campaigns.POST("/:id/leads/:contactId/resume", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.ResumeCampaignLead)
				// Reads many leads' effective holds at once; a POST only because the ids ride in the body.
				campaigns.POST("/:id/leads/bulk/holds", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.BulkGetCampaignLeadHolds)
				campaigns.POST("/:id/leads/:contactId/external-reply", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.MarkExternalReply)
				campaigns.DELETE("/:id/leads/:contactId/external-reply/:replyId", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.UndoExternalReply)
				campaigns.POST("/:id/leads/bulk/external-reply", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns|models.APIPermBulkCampaigns), h.BulkMarkExternalReplies)
				campaigns.POST("/:id/leads/bulk/pause", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns|models.APIPermBulkCampaigns), h.BulkPauseCampaignLeads)
				campaigns.POST("/:id/leads/bulk/resume", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns|models.APIPermBulkCampaigns), h.BulkResumeCampaignLeads)

				// Contacts copied on every email to one lead, so colleagues
				// share one thread. The answers carry contact details, hence
				// the contacts gate too. PUT replaces the list, so retries are
				// safe.
				campaigns.GET("/:id/leads/:contactId/cc", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetCampaignLeadCC)
				campaigns.PUT("/:id/leads/:contactId/cc", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.SetCampaignLeadCC)
				// Review: approving puts mail in motion, hence the send gate.
				// Retry behavior is stated on each handler; rewrite: true is charged again by design.
				readContacts := m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts)
				campaigns.GET("/:id/review", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetCampaignReview)
				campaigns.PUT("/:id/review", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.SetCampaignReview)
				campaigns.GET("/:id/review/leads", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), readContacts, h.ListCampaignReviewLeads)
				campaigns.POST("/:id/review/approve", m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.ApproveCampaignReviewLeads)
				campaigns.POST("/:id/review/reopen", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.ReopenCampaignReviewLeads)
				campaigns.POST("/:id/review/write", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), m.RequireAccess(models.PermUseAI, models.APIPermWriteCampaigns), h.WriteCampaignReviewAI)
				campaigns.GET("/:id/leads/:contactId/emails", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), readContacts, h.GetCampaignLeadEmails)
				campaigns.PUT("/:id/leads/:contactId/emails/:stepId", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), readContacts, h.PutCampaignLeadEmail)
				campaigns.DELETE("/:id/leads/:contactId/emails/:stepId", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), readContacts, h.DeleteCampaignLeadEmail)
				campaigns.POST("/:id/leads/:contactId/emails/:stepId/write", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), m.RequireAccess(models.PermUseAI, models.APIPermWriteCampaigns), readContacts, h.WriteCampaignLeadEmailAI)
				campaigns.GET("/:id/leads/:contactId/cc/suggestions", m.RequireOrganization(), m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.SuggestCampaignLeadCC)

				sequences := campaigns.Group("/:id/steps")
				{
					sequences.GET("", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.GetSequences)
					sequences.POST("", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.CreateSequence)
					sequences.POST("/append", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.AppendSequence)
					// Static "reorder" sits beside the ":sid" param route; Gin routes
					// the static segment first, so /:id/steps/reorder never collides
					// with /:id/steps/:sid.
					sequences.PATCH("/reorder", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.ReorderSteps)
					sequences.PATCH("/:sid", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.UpdateSequence)
					sequences.DELETE("/:sid", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.DeleteSequence)
				}
				// Position-only persist for the sequence canvas (drag-to-stick);
				// cosmetic and unaudited. Kept off the /steps/:sid path so it does
				// not collide with the step param route.
				campaigns.PATCH("/:id/step-layout", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.PatchSequenceLayout)
			}

			generation := protected.Group("/generation")
			generation.Use(m.RateLimitMiddleware(models.RateLimitWrite))
			{
				// The second RequireAccess layers the use-AI member gate on top
				// for JWT callers; API keys re-check the same API bit, which is
				// a no-op.
				generation.POST("/write", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), m.RequireAccess(models.PermUseAI, models.APIPermWriteCampaigns), h.GenerateWriting)
				generation.POST("/edit", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), m.RequireAccess(models.PermUseAI, models.APIPermWriteCampaigns), h.GenerateEdit)
				// Preview a per-recipient AI variable block (editor "Preview" button).
				generation.POST("/ai-variable", m.RequireOrganization(), m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), m.RequireAccess(models.PermUseAI, models.APIPermWriteCampaigns), h.GenerateAIVariable)
			}

			// AI skills (org playbooks). CRUD gated on manage_settings (JWT) or
			// the AI_AGENT scope (API key); a key's writes also need its creator
			// to hold manage_settings. Every mutation audits (ai_skill).
			skillsGroup := protected.Group("/ai/skills")
			skillsGroup.Use(m.RequireOrganization())
			{
				skillWrite := m.RequireKeyHolder(models.PermManageSettings)
				skillsGroup.GET("", m.RequireAccess(models.PermManageSettings, models.APIPermAIAgent), h.ListSkills)
				skillsGroup.POST("", m.RequireAccess(models.PermManageSettings, models.APIPermAIAgent), skillWrite, h.CreateSkill)
				skillsGroup.PATCH("/:id", m.RequireAccess(models.PermManageSettings, models.APIPermAIAgent), skillWrite, h.UpdateSkill)
				skillsGroup.DELETE("/:id", m.RequireAccess(models.PermManageSettings, models.APIPermAIAgent), skillWrite, h.DeleteSkill)
			}

			// REST tool calls check use_ai for sessions and per-tool permissions for all callers.
			agentTools := protected.Group("/ai/tools")
			agentTools.Use(m.RequireOrganization())
			{
				agentTools.GET("", m.RateLimitMiddleware(models.RateLimitRead), h.ListAgentTools)
				agentTools.POST("/:name/call", m.RateLimitMiddleware(models.RateLimitWrite), h.CallAgentTool)
			}

			// Advisor. Every route is an analytics read of the org's sending
			// posture; apply/undo then run the fix through the AI tool registry
			// as the caller, which enforces the permission the change needs.
			advisorGroup := protected.Group("/advisor")
			advisorGroup.Use(m.RequireOrganization())
			{
				advisorGroup.GET("/recommendations", m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.ListAdvisorFindings)
				advisorGroup.GET("/summary", m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.GetAdvisorSummary)
				advisorGroup.GET("/settings", m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.GetAdvisorSettings)

				advisorWrite := advisorGroup.Group("")
				advisorWrite.Use(m.RateLimitMiddleware(models.RateLimitWrite))
				{
					advisorWrite.POST("/refresh", m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.RefreshAdvisor)
					advisorWrite.POST("/recommendations/:id/apply", m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.ApplyAdvisorFinding)
					advisorWrite.POST("/recommendations/:id/undo", m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.UndoAdvisorFinding)
					advisorWrite.POST("/recommendations/:id/snooze", m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.SnoozeAdvisorFinding)
					advisorWrite.POST("/recommendations/:id/dismiss", m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.DismissAdvisorFinding)
					advisorWrite.POST("/recommendations/:id/feedback", m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.SubmitAdvisorFeedback)
				}
			}

			// Lead finder: businesses found on a map become leads, then contacts.
			// Leads are prospect contacts, so the contact permissions gate them.
			leads := protected.Group("/leads")
			leads.Use(m.RateLimitMiddleware(models.RateLimitWrite), middleware.UUIDParams("id", "personId"))
			{
				viewLeads := m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts)
				writeLeads := m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts)
				bulkLeads := m.RequireAccess(models.PermManageContacts, models.APIPermBulkContacts)
				leads.GET("/config", viewLeads, h.LeadFinderConfig)
				leads.GET("/geocode", viewLeads, h.LeadFinderGeocode)
				leads.POST("/search", writeLeads, h.SearchLeads)
				leads.POST("/query", viewLeads, h.QueryLeads)
				leads.POST("/points", viewLeads, h.LeadPoints)
				leads.POST("/facets", viewLeads, h.LeadFacets)
				leads.POST("/export", viewLeads, h.ExportLeads)
				leads.PATCH("", bulkLeads, h.UpdateLeads)
				leads.DELETE("", bulkLeads, h.DeleteLeads)
				leads.POST("/enrich", bulkLeads, h.EnrichLeads)
				leads.GET("/enrichments", viewLeads, h.LeadEnrichmentRuns)
				leads.GET("/enrichments/:id", viewLeads, h.LeadEnrichmentRun)
				leads.POST("/contacts", bulkLeads, h.AddLeadsToContacts)
				leads.GET("/searches", viewLeads, h.LeadSearches)
				leads.PATCH("/searches/:id", writeLeads, h.UpdateLeadSearch)
				leads.DELETE("/searches/:id", writeLeads, h.DeleteLeadSearch)
				leads.GET("/:id", viewLeads, h.GetLead)
				leads.PATCH("/:id", writeLeads, h.UpdateLead)
				leads.POST("/:id/people", writeLeads, h.AddLeadPerson)
				leads.PATCH("/:id/people/:personId", writeLeads, h.UpdateLeadPerson)
				leads.DELETE("/:id/people/:personId", writeLeads, h.DeleteLeadPerson)
				leads.POST("/:id/people/:personId/find-email", writeLeads, h.FindLeadPersonEmail)
			}

			contacts := protected.Group("/contacts")
			contacts.Use(m.RateLimitMiddleware(models.RateLimitWrite), middleware.UUIDParams("id"))
			{
				contacts.POST("/search", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.SearchContacts)
				contacts.POST("", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.AddContacts)
				contacts.DELETE("", m.RequireAccess(models.PermManageContacts, models.APIPermBulkContacts), h.DeleteContactBulk)
				contacts.PATCH("", m.RequireAccess(models.PermManageContacts, models.APIPermBulkContacts), h.UpdateContactBulk)
				// Address verification: who checks this workspace's contacts,
				// and the member actions (re-verify, mark deliverable).
				contacts.GET("/verification", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetContactVerification)
				contacts.POST("/verification", m.RequireAccess(models.PermManageContacts, models.APIPermBulkContacts), h.RequestContactVerification)
				// Import + export power-tools. Read-only export gates on
				// ReadContacts; the import endpoints write and so use the
				// stricter Write/Bulk scopes that the rest of the contact
				// write paths already use.
				contacts.POST("/export", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ExportContacts)
				contacts.POST("/import/preview", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.ImportPreviewContacts)
				contacts.POST("/import/commit", m.RequireAccess(models.PermManageContacts, models.APIPermBulkContacts), h.ImportCommitContacts)
				// Background imports: upload once as a draft, analyse, start, and
				// follow; every read and write is scoped to the organization.
				contacts.POST("/imports", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.CreateContactImport)
				contacts.GET("/imports", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListContactImports)
				contacts.GET("/imports/:id", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetContactImport)
				contacts.PATCH("/imports/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.SaveContactImportDraft)
				contacts.POST("/imports/:id/analyze", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.AnalyzeContactImport)
				contacts.POST("/imports/:id/start", m.RequireAccess(models.PermManageContacts, models.APIPermBulkContacts), h.StartContactImport)
				contacts.POST("/imports/:id/cancel", m.RequireAccess(models.PermManageContacts, models.APIPermBulkContacts), h.CancelContactImport)
				contacts.GET("/imports/:id/failed.csv", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.DownloadContactImportFailures)
				contacts.PATCH("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.UpdateContact)
				contacts.DELETE("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.DeleteContact)

				// Resolve a sender address to a contact (unibox CRM panel).
				// Registered before /:id so the fixed path wins over the catch-all.
				// A thread_id reads the unibox, so it needs unibox access as well.
				contacts.GET("/lookup", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts),
					m.RequireAccessWithQuery("thread_id", models.PermAccessUnibox, models.APIPermReadUnibox), h.LookupContactByEmail)

				// Distinct custom-field keys across the org's contacts, for the
				// dashboard variable picker. Fixed path, so before /:id.
				contacts.GET("/custom-fields", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListContactCustomFields)

				// Contact 360 view: hydrated detail, every email sent to
				// the contact, and the merged activity timeline.
				contacts.GET("/:id", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetContact)
				contacts.GET("/:id/emails", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListContactEmails)
				contacts.GET("/:id/emails/:task_id", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts),
					m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetContactEmail)
				contacts.GET("/:id/timeline", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListContactTimeline)
				contacts.GET("/:id/campaigns", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListContactCampaignStates)
				contacts.GET("/:id/segments", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListContactSegments)

				// AI contact research (dedicated AI_RESEARCH scope; JWT callers by
				// the matching contact permission). Batch queues and drains in the
				// background; the sync run executes in the request.
				contacts.POST("/research/batch", m.RequireAccess(models.PermManageContacts, models.APIPermAIResearch), h.BatchResearch)
				contacts.POST("/:id/research", m.RequireAccess(models.PermManageContacts, models.APIPermAIResearch), h.ResearchContact)
				contacts.GET("/:id/research", m.RequireAccess(models.PermViewContacts, models.APIPermAIResearch), h.ListContactResearch)

				// CRM: Notes & Activities (under contacts)
				contacts.GET("/:id/notes", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListContactNotes)
				contacts.POST("/:id/notes", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.CreateContactNote)
				contacts.PATCH("/:id/notes/:noteId", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.UpdateContactNote)
				contacts.DELETE("/:id/notes/:noteId", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.DeleteContactNote)
				contacts.GET("/:id/activities", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListContactActivities)
				contacts.GET("/:id/deals", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.GetDealsByContact)
				// The contact's linked Salesforce record, deals included, so API keys
				// need the CRM read bit; writing to Salesforce is an integration action.
				contacts.GET("/:id/salesforce", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.GetContactSalesforce)
				contacts.POST("/:id/salesforce/sync", m.RequireAccess(models.PermUseIntegrations, models.APIPermIntegrations), h.SyncContactSalesforce)
				contacts.DELETE("/:id/salesforce/links/:linkId", m.RequireAccess(models.PermUseIntegrations, models.APIPermIntegrations), h.UnlinkContactSalesforce)
			}

			// Migrations from another outreach tool. The service also requires the
			// campaign and mailbox permissions for those kinds; the protected group
			// already honours Idempotency-Key on the POSTs.
			toolMigrations := protected.Group("/migrations")
			toolMigrations.Use(m.RequireOrganization(), m.RequireAccess(models.PermManageContacts, models.APIPermImportTools),
				m.RateLimitMiddleware(models.RateLimitWrite), middleware.UUIDParams("id"))
			{
				toolMigrations.GET("/providers", h.ListToolMigrationProviders)
				toolMigrations.GET("", h.ListToolMigrations)
				toolMigrations.POST("", h.CreateToolMigration)
				toolMigrations.GET("/:id", h.GetToolMigration)
				toolMigrations.POST("/:id/start", h.StartToolMigration)
				toolMigrations.POST("/:id/cancel", h.CancelToolMigration)
				toolMigrations.POST("/:id/link-senders", h.LinkToolMigrationSenders)
				toolMigrations.DELETE("/:id", h.DismissToolMigration)
			}

			// Group endpoints map to the resources they organize: campaign
			// Segments: saved contact audiences. Contact permissions on both
			// sides, since a segment is only a view over contacts.
			segments := protected.Group("/segments")
			segments.Use(m.RateLimitMiddleware(models.RateLimitWrite))
			{
				segments.GET("", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListSegments)
				segments.GET("/fields", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListSegmentFields)
				segments.POST("/preview", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.PreviewSegment)
				segments.POST("", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.CreateSegment)
				segments.GET("/:id", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetSegment)
				segments.PATCH("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.UpdateSegment)
				segments.DELETE("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.DeleteSegment)
				segments.POST("/:id/members", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.SetSegmentMembers)
				segments.POST("/:id/members/lookup", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetSegmentMemberModes)
				segments.GET("/:id/overrides", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListSegmentOverrides)
				segments.POST("/:id/add-to-campaign", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.AddSegmentToCampaign)
			}

			// Client reports: analytics shared outside the workspace. Reading takes
			// view_analytics; changing a report, its link or its schedule also
			// takes manage_campaigns, because a link shows the numbers to anyone.
			reports := protected.Group("/reports")
			reports.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitAnalytics))
			{
				readReports := m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics)
				manageReports := m.RequireAccess(models.PermViewAnalytics|models.PermManageCampaigns, models.APIPermManageReports)
				reports.GET("", readReports, h.ListClientReports)
				reports.POST("", manageReports, h.CreateClientReport)
				reports.GET("/:id", readReports, h.GetClientReport)
				reports.GET("/:id/preview", readReports, h.PreviewClientReport)
				reports.PATCH("/:id", manageReports, h.UpdateClientReport)
				reports.DELETE("/:id", manageReports, h.DeleteClientReport)
				reports.POST("/:id/link", manageReports, h.CreateClientReportLink)
				reports.DELETE("/:id/link", manageReports, h.RevokeClientReportLink)
				reports.PUT("/:id/schedule", manageReports, h.SetClientReportSchedule)
				reports.DELETE("/:id/schedule", manageReports, h.DeleteClientReportSchedule)
			}

			// folders, email-account tags, and contact categories.
			// Forms: hosted lead capture. Contact permissions on both sides,
			// since a form exists only to create and update contacts.
			forms := protected.Group("/forms")
			forms.Use(m.RateLimitMiddleware(models.RateLimitWrite))
			{
				forms.GET("", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListForms)
				forms.GET("/config", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetFormsConfig)
				// The custom forms domain is workspace-wide branding, so it
				// sits behind the settings gate rather than the contacts one.
				// Static siblings, declared before the /:id routes.
				forms.GET("/domain", m.RequireOrganization(), m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetFormsDomain)
				forms.PUT("/domain", m.RequireOrganization(), m.RequireAccess(models.PermManageSettings, models.APIPermWriteContacts), h.SetFormsDomain)
				forms.POST("/domain/verify", m.RequireOrganization(), m.RequireAccess(models.PermManageSettings, models.APIPermWriteContacts), h.VerifyFormsDomain)
				forms.POST("", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.CreateForm)
				forms.GET("/:id", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetForm)
				forms.PATCH("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.UpdateForm)
				forms.DELETE("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.DeleteForm)
				forms.GET("/:id/submissions", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListFormSubmissions)
				forms.DELETE("/:id/submissions/:sid", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.DeleteFormSubmission)
				forms.GET("/:id/stats", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.GetFormStats)
				// Minting writes a link row, hence the manage gate on a GET.
				forms.GET("/:id/links/:contactID", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.MintFormLink)
				forms.POST("/:id/assets/:kind", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.UploadFormAsset)
				forms.DELETE("/:id/assets/:kind", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.DeleteFormAsset)
			}

			grouph.New(protected, h.FolderService, h.AuditService, "folders", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns))
			grouph.New(protected, h.TagService, h.AuditService, "tags", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails))
			grouph.New(protected, h.CategoryService, h.AuditService, "categories", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts))

			unibox := protected.Group("/unibox")
			unibox.Use(m.RateLimitMiddleware(models.RateLimitRead))
			{
				unibox.GET("", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetUniboxIncoming)
				unibox.GET("/waiting-on-me", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetUniboxWaitingOnMe)
				unibox.GET("/count", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetUnseenCount)
				unibox.GET("/overview", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetUniboxOverview)
				unibox.GET("/thread", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetUniboxThread)

				// Conversation labels — read the set on a thread, or replace
				// it wholesale (idempotent PUT). Registered before /:id so the
				// fixed path wins over the catch-all.
				unibox.GET("/thread/labels", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetUniboxThreadLabels)
				unibox.PUT("/thread/labels", m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.SetUniboxThreadLabels)

				unibox.PATCH("/seen", m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.UniboxMarkSeen)
				unibox.PATCH("/folder", m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.UniboxMoveFolder)
				unibox.POST("/reply", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.UniboxReply)
				// A file a reply or agent draft then names in attachment_ids.
				unibox.POST("/attachments", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.UploadUniboxAttachment)
				// Compose: send a brand-new outbound email. The candidates
				// endpoint scores mailboxes for a recipient (affinity, budget,
				// auth) so the picker and Auto mode can explain their choice.
				unibox.GET("/compose/candidates", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetComposeCandidates)
				unibox.POST("/compose", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.UniboxCompose)
				// Grounded AI draft for compose: contact + history + voice
				// profile context; may return a clarifying question instead
				// of a draft. Charges credits, never sends.
				unibox.POST("/compose/draft", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), m.RequireAccess(models.PermUseAI, models.APIPermReadUnibox), h.DraftCompose)
				// Autosaved compose drafts (per-user; client-generated ids
				// make the PUT idempotent for debounced autosave).
				unibox.GET("/drafts", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.ListComposeDrafts)
				unibox.PUT("/drafts/:id", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.UpsertComposeDraft)
				unibox.DELETE("/drafts/:id", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.DeleteComposeDraft)
				// AI reply draft: context-grounded, charges credits, never sends.
				unibox.POST("/reply/draft", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), m.RequireAccess(models.PermUseAI, models.APIPermReadUnibox), h.DraftReply)

				// Inbox agent drafts (M10): review the pending drafts the agent
				// suggested on inbound human replies, then approve-and-send or
				// discard. Approve reuses the normal reply send path. Registered
				// before /:id so the fixed path wins over the catch-all.
				unibox.GET("/agent-drafts", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.ListAgentDrafts)
				unibox.POST("/agent-drafts/:id/approve", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.ApproveAgentDraft)
				unibox.POST("/agent-drafts/:id/discard", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.DiscardAgentDraft)
				// External drafts (an API key writing the reply it generated): upsert the
				// thread's pending draft so the team reviews it in the same Drafts view.
				unibox.PUT("/ai-drafts/by-thread", m.RequireOrganization(), m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.UpsertThreadDraft)

				// Snoozes — POST/DELETE on a thread, GET lists active ones.
				unibox.GET("/snoozes", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.ListUniboxSnoozes)
				unibox.POST("/snooze", m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.CreateUniboxSnooze)
				unibox.DELETE("/snooze", m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.DeleteUniboxSnooze)

				// Scheduled-sends review + cancel. DELETE is DB-only —
				// we don't pay Cloud Tasks to delete the queued task; the
				// handler short-circuits on cancelled status when it fires.
				unibox.GET("/scheduled", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.ListUniboxScheduled)
				unibox.DELETE("/scheduled/:task_id", m.RequireAccess(models.PermAccessUnibox, models.APIPermWriteUnibox), h.CancelUniboxScheduled)

				// Keep message routes after the fixed-name routes.
				unibox.GET("/:id/reply-history", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetUniboxReplyHistory)
				unibox.GET("/:id", m.RequireAccess(models.PermAccessUnibox, models.APIPermReadUnibox), h.GetUniboxEmail)
			}

			// API key management. JWT users need PermManageAPIKeys; API keys
			// need the APIPermAPIKeys self-service bit. This lets an integration
			// rotate its own keys without going through the dashboard.
			// Self-revocation, outside the API_KEYS gate below on purpose: any
			// valid key may end itself, which is what makes signing a machine
			// out actually end its access.
			protected.DELETE("/api-keys/self", middleware.RefuseAgencyKey(), m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite), h.RevokeOwnAPIKey)

			apiKeys := protected.Group("/api-keys")
			// Agency keys manage no workspace keys; their own are managed from the agency.
			apiKeys.Use(middleware.RefuseAgencyKey(), m.RequireOrganization(), m.RequireAccess(models.PermManageAPIKeys, models.APIPermAPIKeys))
			apiKeys.Use(m.RateLimitMiddleware(models.RateLimitWrite))
			{
				apiKeys.GET("", h.ListAPIKeys)
				// A new key is a durable credential that outlives the session
				// that made it, so a session caller confirms first. A key caller
				// has no session to confirm; an OAuth app token never manages keys.
				apiKeys.POST("", middleware.RefuseOAuth(), middleware.RequireFreshAuth(), h.CreateAPIKey)
				apiKeys.GET("/permissions", h.ListAPIPermissions)
				apiKeys.GET("/usage/summary", h.GetAPIKeyUsageSummary)
				apiKeys.GET("/usage/analytics", h.GetAPIKeyAnalytics)
				apiKeys.GET("/:id", h.GetAPIKey)
				apiKeys.PATCH("/:id", middleware.RefuseOAuth(), middleware.RequireFreshAuth(), h.UpdateAPIKey)
				apiKeys.DELETE("/:id", middleware.RefuseOAuth(), h.RevokeAPIKey)
				// Revoking ends a key; deleting removes the row and its usage
				// logs. Separate paths so neither can be reached by accident.
				apiKeys.DELETE("/:id/permanent", middleware.RefuseOAuth(), h.DeleteAPIKey)
				apiKeys.GET("/:id/analytics", h.GetAPIKeyAnalytics)
				apiKeys.GET("/:id/logs", h.ListAPIKeyUsageLogs)
			}

			// Analytics endpoints
			analytics := protected.Group("/analytics")
			analytics.Use(m.RateLimitMiddleware(models.RateLimitAnalytics), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics))
			{
				analytics.GET("/dashboard", h.GetDashboardAnalytics)
				analytics.GET("/direct", h.GetDirectMailAnalytics)
				// Automatic inbox tagging: the phase-1 review surface (read-only).
				analytics.GET("/inbox-tagging", h.GetInboxTaggingReview)
				analytics.GET("/deliverability", m.RequireOrganization(), h.GetDeliverabilityDashboard)
				analytics.GET("/warmup", h.GetWarmupAnalytics)
				analytics.GET("/warmup/placement", m.RequireOrganization(), h.GetWarmupPlacement)
				analytics.GET("/campaigns/compare", h.CompareCampaigns)
				analytics.GET("/campaigns/:id", middleware.RequireCampaignParam("id"), h.GetCampaignAnalytics)
				analytics.GET("/campaigns/:id/daily", middleware.RequireCampaignParam("id"), h.GetCampaignDailyStats)
				analytics.GET("/campaigns/:id/hourly", middleware.RequireCampaignParam("id"), h.GetCampaignHourlyStats)
				analytics.GET("/accounts", h.GetAllAccountStatuses)
				analytics.GET("/accounts/:id", middleware.RequireEmailAccountParam("id"), h.GetAccountStatus)
				analytics.GET("/usage", h.GetUsageOverview)
			}

			// Inbox placement tests: a template or campaign step sent to a seed
			// panel from a real mailbox. Reads are analytics; starting one sends
			// mail, so it takes the campaign-sending gate like a test email.
			placementTests := protected.Group("/placement")
			placementTests.Use(m.RequireOrganization())
			{
				placementTests.GET("/overview", m.RateLimitMiddleware(models.RateLimitAnalytics), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.GetPlacementOverview)
				placementTests.GET("/tests", m.RateLimitMiddleware(models.RateLimitAnalytics), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.ListPlacementTests)
				placementTests.GET("/tests/:id", m.RateLimitMiddleware(models.RateLimitAnalytics), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.GetPlacementTest)
				placementTests.POST("/tests", m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.CreatePlacementTest)
				placementTests.POST("/tests/:id/cancel", m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.CancelPlacementTest)
				// Batches: one test run from many senders, started a few at a time.
				placementTests.GET("/batches", m.RateLimitMiddleware(models.RateLimitAnalytics), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.ListPlacementBatches)
				placementTests.GET("/batches/:id", m.RateLimitMiddleware(models.RateLimitAnalytics), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.GetPlacementBatch)
				placementTests.GET("/batches/:id/senders", m.RateLimitMiddleware(models.RateLimitAnalytics), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.ListPlacementBatchSenders)
				placementTests.POST("/batches/preview", m.RateLimitMiddleware(models.RateLimitAnalytics), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.PreviewPlacementBatch)
				placementTests.POST("/batches", m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.CreatePlacementBatch)
				placementTests.POST("/batches/:id/cancel", m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns), h.CancelPlacementBatch)
				placementTests.GET("/coverage", m.RateLimitMiddleware(models.RateLimitAnalytics), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAnalytics), h.GetPlacementCoverage)
				placementTests.GET("/seeds", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadEmails), h.ListPlacementSeeds)
				placementTests.PUT("/seeds/:id", m.RequireAccess(models.PermManageEmails, models.APIPermWriteEmails), middleware.RequireEmailAccountParam("id"), h.SetPlacementSeed)
			}

			// Audit logs
			auditLogs := protected.Group("/audit-logs")
			auditLogs.Use(m.RateLimitMiddleware(models.RateLimitRead), m.RequireAccess(models.PermViewAnalytics, models.APIPermReadAuditLogs))
			{
				auditLogs.GET("", h.GetAuditLogs)
			}

			// Realtime websocket bootstrap is JWT-only — the websocket itself
			// has its own session-based auth.
			realtime := jwtOnly.Group("/realtime")
			{
				realtime.GET("/info", h.GetRealtimeInfo)
			}

			// Advanced outreach controls (org-scoped)
			outreach := protected.Group("/outreach")
			outreach.Use(m.RequireOrganization(), m.RequireAccess(models.PermManageSettings, models.APIPermWriteCampaigns))
			{
				outreach.GET("/settings", h.GetOutreachSettings)
				outreach.PATCH("/settings", h.UpdateOutreachSettings)
				outreach.PATCH("/settings/merge", h.UpdateOutreachSettings)
			}

			// The workspace suppression list (org-scoped). Reading it is a
			// contacts read; adding or lifting an entry changes who gets mail,
			// so it needs the contacts write permission.
			suppressions := protected.Group("/suppressions")
			suppressions.Use(m.RequireOrganization())
			{
				suppressions.GET("", m.RateLimitMiddleware(models.RateLimitRead), m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListSuppressions)
				suppressions.POST("", m.RateLimitMiddleware(models.RateLimitWrite), m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.AddSuppressions)
				suppressions.DELETE("/:id", m.RateLimitMiddleware(models.RateLimitWrite), m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.RemoveSuppression)
			}

			// Deliverability event ingestion (org-scoped). API-key callable so
			// downstream pipelines (e.g. SES bounce processors) can post events
			// without a human in the loop.
			deliverability := protected.Group("/deliverability")
			deliverability.Use(m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermWriteCampaigns))
			{
				deliverability.POST("/events", h.IngestDeliverabilityEvent)
			}

			// Task dead letter operations (org-scoped). Requires SendCampaigns
			// because a replay actually re-dispatches mail.
			taskOps := protected.Group("/tasks")
			taskOps.Use(m.RequireOrganization(), m.RequireAccess(models.PermSendCampaigns, models.APIPermSendCampaigns))
			{
				taskOps.GET("/dlq", h.ListTaskDeadLetters)
				taskOps.POST("/dlq/:id/replay", h.ReplayTaskDeadLetter)
			}

			// Customer-facing webhooks (org-scoped).
			webhooks := protected.Group("/webhooks")
			webhooks.Use(m.RequireOrganization(), m.RequireAccess(models.PermManageSettings, models.APIPermWebhooks), m.RateLimitMiddleware(models.RateLimitWrite))
			webhooks.Use(h.ScopeConnectionWebhooks)
			{
				webhooks.GET("", h.ListWebhookEndpoints)
				webhooks.POST("", middleware.RequireFreshAuth(), h.CreateWebhookEndpoint)
				// Discovery + cross-endpoint views (static paths; sit beside :id).
				webhooks.GET("/event-types", h.ListWebhookEventCatalog)
				webhooks.GET("/deliveries", h.ListWebhookDeliveries)
				webhooks.POST("/deliveries/:deliveryId/redeliver", h.RedeliverWebhookDelivery)
				webhooks.GET("/throttle-drops", h.ListWebhookDrops)
				webhooks.PATCH("/:id", middleware.RequireFreshAuth(), h.UpdateWebhookEndpoint)
				webhooks.DELETE("/:id", h.DeleteWebhookEndpoint)
				webhooks.POST("/:id/rotate-secret", middleware.RequireFreshAuth(), h.RotateWebhookSecret)
				webhooks.POST("/:id/verify", h.VerifyWebhookEndpoint)
				webhooks.GET("/:id/deliveries", h.ListWebhookDeliveries)
			}

			// Third-party integrations (org-scoped). Reads are reachable by both
			// settings managers AND operational integration users (PermUseIntegrations)
			// so contextual integration actions show up everywhere they belong;
			// connecting + configuring stays gated on PermManageSettings. Pushing
			// records on demand is an operational action (PermUseIntegrations).
			integrations := protected.Group("/integrations")
			integrations.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				read := m.RequireAnyAccess(models.APIPermIntegrations, models.PermManageSettings, models.PermUseIntegrations)
				write := m.RequireAccess(models.PermManageSettings, models.APIPermIntegrations)
				operate := m.RequireAccess(models.PermUseIntegrations, models.APIPermIntegrations)

				integrations.GET("/catalog", read, h.ListIntegrationCatalog)
				// Community directory: listed apps for discovery, any published app by its link.
				integrations.GET("/community", read, h.ListCommunityApps)
				integrations.GET("/community/:slug", read, h.GetCommunityApp)
				integrations.GET("/connections", read, h.ListIntegrationConnections)
				integrations.POST("/connections", write, h.ConnectIntegration)
				integrations.GET("/connections/:id", read, h.GetIntegrationConnection)
				integrations.PATCH("/connections/:id/config", write, h.UpdateConnectionConfig)
				integrations.DELETE("/connections/:id", write, h.DisconnectIntegration)
				integrations.GET("/connections/:id/events", read, h.ListConnectionEventSubscriptions)
				integrations.POST("/connections/:id/events", write, h.CreateConnectionEventSubscription)
				integrations.DELETE("/connections/:id/events/:eventId", write, h.DeleteConnectionEventSubscription)
				integrations.GET("/connections/:id/field-mappings", read, h.ListConnectionFieldMappings)
				integrations.PUT("/connections/:id/field-mappings", write, h.ReplaceConnectionFieldMappings)
				integrations.GET("/connections/:id/runs", read, h.ListConnectionSyncRuns)
				integrations.GET("/connections/:id/webhook-secret", write, middleware.RequireFreshAuth(), h.GetConnectionWebhookSecret)
				integrations.PUT("/connections/:id/signing-key", write, h.SetConnectionSigningKey)
				integrations.POST("/connections/:id/rotate-inbound-url", write, h.RotateConnectionInboundURL)
				integrations.POST("/connections/:id/test", write, h.TestConnection)
				integrations.POST("/connections/:id/push", operate, h.PushContactsToIntegration)
				// Bookings carry invitee details, so they are read like contacts.
				integrations.GET("/bookings", m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts), h.ListMeetingBookings)

				// Native Salesforce sync (:id is the connection). Reading health and
				// the activity log is operational; changing what syncs is settings.
				sf := integrations.Group("/salesforce/:id")
				sf.GET("/overview", read, h.SalesforceOverview)
				sf.GET("/settings", read, h.GetSalesforceSettings)
				sf.PUT("/settings", write, h.UpdateSalesforceSettings)
				sf.GET("/metadata", read, h.SalesforceMetadata)
				sf.GET("/users", read, h.SalesforceUsers)
				sf.GET("/list-views", read, h.SalesforceListViews)
				sf.GET("/campaigns", read, h.SalesforceCampaigns)
				sf.POST("/import/preview", operate, h.PreviewSalesforceImport)
				sf.GET("/import-sources", read, h.ListSalesforceImportSources)
				sf.POST("/import-sources", write, h.CreateSalesforceImportSource)
				sf.PATCH("/import-sources/:sourceId", write, h.UpdateSalesforceImportSource)
				sf.POST("/import-sources/:sourceId/run", operate, h.RunSalesforceImportSource)
				sf.DELETE("/import-sources/:sourceId", write, h.DeleteSalesforceImportSource)
				sf.GET("/activity", read, h.ListSalesforceActivity)
				sf.POST("/activity/retry", write, h.RetrySalesforceActivity)
				sf.POST("/sync-now", operate, h.SalesforceSyncNow)

				// Apollo (:id is the connection). Enrichment writes contacts and
				// spends the customer's Apollo credits, so it takes both gates.
				ap := integrations.Group("/apollo/:id")
				ap.GET("", read, h.ApolloOverview)
				ap.PUT("/key", write, h.ReplaceApolloKey)
				ap.GET("/lists", read, h.ApolloLists)
				ap.POST("/import/preview", operate, h.PreviewApolloImport)
				ap.GET("/import-sources", read, h.ListApolloImportSources)
				ap.POST("/import-sources", write, h.CreateApolloImportSource)
				ap.PATCH("/import-sources/:sourceId", write, h.UpdateApolloImportSource)
				ap.POST("/import-sources/:sourceId/run", operate, h.RunApolloImportSource)
				ap.DELETE("/import-sources/:sourceId", write, h.DeleteApolloImportSource)
				ap.GET("/enrichments", read, h.ListApolloEnrichments)
				ap.POST("/enrichments", operate, m.RequireAccess(models.PermManageContacts, models.APIPermBulkContacts), h.StartApolloEnrichment)
				ap.GET("/enrichments/:runId", read, h.GetApolloEnrichment)

				// CompanyEnrich research spends provider credits; contact enrichment
				// additionally requires permission to edit the selected contact.
				ce := integrations.Group("/companyenrich/:id")
				ce.POST("/query", operate, h.CompanyEnrichQuery)
				ce.POST("/enrich-contact", operate, m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.EnrichCompanyEnrichContact)

				// Clay (:id is the connection).
				cl := integrations.Group("/clay/:id")
				cl.GET("", read, h.GetClaySettings)
				cl.PATCH("", write, h.UpdateClaySettings)
			}

			// Meetings (org-scoped). Booked calls from connected scheduling
			// providers (Calendly / Cal.com), surfaced as a first-class CRM list.
			// Read-only and reachable by anyone who can view contacts.
			meetings := protected.Group("/meetings")
			meetings.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				meetingsRead := m.RequireAccess(models.PermViewContacts, models.APIPermReadContacts)
				meetingsWrite := m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts)
				meetings.GET("", meetingsRead, h.SearchMeetings)
				meetings.GET("/summary", meetingsRead, h.MeetingsSummary)
				meetings.POST("", meetingsWrite, h.CreateMeeting)
				meetings.DELETE("/:id", meetingsWrite, h.DeleteMeeting)
			}

			// Automations (org-scoped). The visual flow builder: a trigger event +
			// action steps across integrations. Reads reachable by operational
			// integration users; creating/editing is a settings action, because a
			// flow runs as the workspace.
			automations := protected.Group("/automations")
			automations.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				aread := m.RequireAnyAccess(models.APIPermIntegrations, models.PermManageSettings, models.PermUseIntegrations)
				awrite := m.RequireAccess(models.PermManageSettings, models.APIPermIntegrations)
				automations.GET("", aread, h.ListAutomations)
				automations.POST("", awrite, h.CreateAutomation)
				automations.GET("/:id", aread, h.GetAutomation)
				automations.PATCH("/:id", awrite, h.UpdateAutomation)
				// Position-only persist (drag-to-stick); cosmetic, unaudited.
				automations.PATCH("/:id/layout", awrite, h.PatchAutomationLayout)
				automations.DELETE("/:id", awrite, h.DeleteAutomation)
				automations.POST("/:id/test", aread, h.TestAutomation)
				automations.GET("/:id/runs", aread, h.ListAutomationRuns)
			}

			// OAuth 2.1 authorization server. Registering/editing apps is a
			// developer-credentials action (the manage-api-keys family) that an
			// OAuth app token never reaches; the authorize + authorized-apps flows
			// are session-only (a human consents in their browser).
			oauthApps := protected.Group("/oauth/applications")
			oauthApps.Use(middleware.RefuseAgencyKey(), m.RequireOrganization(), middleware.RefuseOAuth(), m.RequireAccess(models.PermManageAPIKeys, models.APIPermAPIKeys), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				oauthApps.GET("", h.ListOAuthApplications)
				oauthApps.POST("", h.CreateOAuthApplication)
				oauthApps.GET("/:id", h.GetOAuthApplication)
				oauthApps.PATCH("/:id", h.UpdateOAuthApplication)
				oauthApps.DELETE("/:id", h.DeleteOAuthApplication)
				oauthApps.POST("/:id/rotate-secret", middleware.RequireFreshAuth(), h.RotateOAuthApplicationSecret)
				// The app's logo, stored and set by the server like the workspace logo.
				oauthApps.POST("/:id/logo", h.UploadOAuthApplicationLogo)
				oauthApps.DELETE("/:id/logo", h.DeleteOAuthApplicationLogo)
				// The app's community directory listing.
				oauthApps.GET("/:id/listing", h.GetOAuthAppListing)
				oauthApps.PUT("/:id/listing", h.PutOAuthAppListing)
				oauthApps.DELETE("/:id/listing", h.DeleteOAuthAppListing)
				// App-level webhook subscription: secret reveal/rotate + delivery
				// observability (the per-org endpoints and the cross-org delivery log).
				oauthApps.GET("/:id/webhook-secret", middleware.RequireFreshAuth(), h.GetOAuthAppWebhookSecret)
				oauthApps.POST("/:id/webhook-secret/rotate", middleware.RequireFreshAuth(), h.RotateOAuthAppWebhookSecret)
				oauthApps.GET("/:id/webhook-endpoints", h.ListOAuthAppWebhookEndpoints)
				oauthApps.GET("/:id/webhook-deliveries", h.ListOAuthAppWebhookDeliveries)
			}

			// Logo upload for the app-registration UI. A separate path (not under
			// /applications/:id) so it doesn't collide with the :id param route and
			// can be called during creation, before an app id exists.
			oauthLogo := protected.Group("/oauth/application-logo")
			oauthLogo.Use(middleware.RefuseAgencyKey(), m.RequireOrganization(), middleware.RefuseOAuth(), m.RequireAccess(models.PermManageAPIKeys, models.APIPermAPIKeys), m.RateLimitMiddleware(models.RateLimitWrite))
			oauthLogo.POST("", h.UploadOAuthAppLogo)

			oauthFlow := jwtOnly.Group("/oauth")
			oauthFlow.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				oauthFlow.GET("/authorize/details", h.OAuthAuthorizeDetails)
				// Approving hands a third party a standing credential, so the session confirms first.
				oauthFlow.POST("/authorize", middleware.RequireFreshAuth(), h.OAuthAuthorize)
				oauthFlow.GET("/authorized-apps", h.ListAuthorizedApps)
				oauthFlow.DELETE("/authorized-apps/:id", h.RevokeAuthorizedApp)
				oauthFlow.DELETE("/authorized-apps/:id/launch", h.RevokeAuthorizedAppLaunch)
				// Every member's app authorizations, for the people who manage the workspace's credentials.
				workspaceApps := m.RequireAnyAccess(models.APIPermAPIKeys, models.PermManageAPIKeys, models.PermManageSettings)
				oauthFlow.GET("/workspace-authorizations", workspaceApps, h.ListWorkspaceAuthorizations)
				oauthFlow.DELETE("/workspace-authorizations/:id/members/:userId", workspaceApps, h.RevokeWorkspaceAuthorization)
				oauthFlow.DELETE("/workspace-authorizations/:id/members/:userId/launch", workspaceApps, h.RevokeWorkspaceAuthorizationLaunch)
			}

			// On-demand Google Sheets -> leads sync (org-scoped). A saved "sync
			// source" the user re-runs with "Sync now"; new rows create contacts and
			// existing rows (matched by email) update. Gated under the contacts
			// write permissions because it ultimately upserts contacts. The Google
			// account itself is connected via the existing /integrations/oauth flow
			// with provider "google_sheets".
			leadSync := protected.Group("/lead-sync")
			leadSync.Use(m.RequireOrganization(), m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				leadSync.GET("/google/connection", h.GetLeadSyncGoogleConnection)
				leadSync.POST("/google/spreadsheet", h.GetLeadSyncSpreadsheet)
				leadSync.POST("/google/preview", h.PreviewLeadSync)

				leadSync.GET("/sources", h.ListLeadSyncSources)
				leadSync.POST("/sources", h.CreateLeadSyncSource)
				leadSync.GET("/sources/:id", h.GetLeadSyncSource)
				leadSync.PATCH("/sources/:id", h.UpdateLeadSyncSource)
				leadSync.DELETE("/sources/:id", h.DeleteLeadSyncSource)
				leadSync.POST("/sources/:id/sync", h.SyncLeadSyncSourceNow)
			}

			// Warmup routing rules (org-scoped). Lets customers define
			// preferences for premium-pool partner selection — e.g. send
			// to Gmail recipients only from Google-classified senders.
			warmupRouting := protected.Group("/warmup/routing")
			warmupRouting.Use(m.RequireOrganization(), m.RequireAccess(models.PermManageSettings, models.APIPermWarmupRouting), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				warmupRouting.GET("", h.ListWarmupRoutingRules)
				warmupRouting.POST("", h.CreateWarmupRoutingRule)
				warmupRouting.PATCH("/:id", h.UpdateWarmupRoutingRule)
				warmupRouting.DELETE("/:id", h.DeleteWarmupRoutingRule)
			}

			// Reply templates (org-scoped)
			templates := protected.Group("/templates")
			templates.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				templates.GET("", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadTemplates), h.ListTemplates)
				templates.POST("", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteTemplates), h.CreateTemplate)
				templates.PATCH("/reorder", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteTemplates), h.ReorderTemplates)
				templates.GET("/:id", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadTemplates), h.GetTemplate)
				templates.PATCH("/:id", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteTemplates), h.UpdateTemplate)
				templates.DELETE("/:id", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteTemplates), h.DeleteTemplate)
				templates.POST("/:id/duplicate", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteTemplates), h.DuplicateTemplate)
				templates.POST("/copy-to", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadTemplates), h.CopyTemplatesToWorkspaces)
				templates.POST("/:id/render", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadTemplates), h.RenderTemplate)
				templates.POST("/score", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadTemplates), h.ScoreTemplateContent)
				// The AI half of the same check. It spends the workspace's AI
				// credits, so it takes the WRITE scope even though it writes no
				// template: a read-only key must not be able to spend money.
				// JWT members still need only view_campaigns, plus use_ai,
				// which the second gate layers on as /generation does.
				templates.POST("/analyze", m.RequireAccess(models.PermViewCampaigns, models.APIPermWriteTemplates), m.RequireAccess(models.PermUseAI, models.APIPermWriteTemplates), h.AnalyzeTemplateContent)
			}

			// Workspace image library for email bodies. The bytes are public
			// objects (a recipient's mail client fetches them with no session),
			// so these routes only manage the library, not the reads.
			emailImages := protected.Group("/email-images")
			emailImages.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				emailImages.GET("", m.RequireAccess(models.PermViewCampaigns, models.APIPermReadCampaigns), h.ListEmailImages)
				emailImages.POST("", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.UploadEmailImage)
				emailImages.DELETE("/:id", m.RequireAccess(models.PermManageCampaigns, models.APIPermWriteCampaigns), h.DeleteEmailImage)
			}

			// CRM routes (require org)
			crmGroup := protected.Group("/crm")
			crmGroup.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				pipelines := crmGroup.Group("/pipelines")
				{
					pipelines.GET("", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.ListPipelines)
					pipelines.POST("", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.CreatePipeline)
					pipelines.GET("/:id", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.GetPipeline)
					pipelines.PATCH("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.UpdatePipeline)
					pipelines.DELETE("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.DeletePipeline)
					pipelines.POST("/:id/stages", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.CreateStage)
					pipelines.PATCH("/:id/stages/:stageId", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.UpdateStage)
					pipelines.DELETE("/:id/stages/:stageId", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.DeleteStage)
				}

				deals := crmGroup.Group("/deals")
				{
					deals.GET("", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.ListDeals)
					deals.POST("", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.CreateDeal)
					deals.POST("/search", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.SearchDeals)
					deals.POST("/summary", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.DealsSummary)
					deals.GET("/:id", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.GetDeal)
					deals.PATCH("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.UpdateDeal)
					deals.DELETE("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.DeleteDeal)
				}

				taskTypes := crmGroup.Group("/task-types")
				{
					taskTypes.GET("", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.ListTaskTypes)
					taskTypes.POST("", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.CreateTaskType)
					taskTypes.PATCH("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.UpdateTaskType)
					taskTypes.DELETE("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.DeleteTaskType)
				}

				// CRM mode: Warmbly's own CRM or a connected one (HubSpot, Pipedrive).
				// Every member reads the mode; changing it is a settings change.
				crmRead := m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM)
				crmWrite := m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM)
				crmAdmin := m.RequireAccess(models.PermManageSettings, models.APIPermIntegrations)
				crmGroup.GET("/settings", crmRead, h.GetCRMSettings)
				crmGroup.PUT("/settings", crmAdmin, h.UpdateCRMSettings)
				crmGroup.GET("/metadata", crmRead, h.GetCRMMetadata)
				crmGroup.GET("/owners", crmRead, h.ListCRMOwners)
				crmGroup.PUT("/owners/:externalId", crmAdmin, h.MapCRMOwner)
				crmGroup.GET("/sync", crmRead, h.GetCRMSyncHealth)
				crmGroup.POST("/sync", crmAdmin, h.SyncCRMNow)
				crmGroup.POST("/sync/retry", crmAdmin, h.RetryCRMSyncFailures)
				crmGroup.POST("/sync/discard", crmAdmin, h.DiscardCRMSyncFailures)
				crmGroup.GET("/backfill", crmAdmin, h.GetCRMBackfill)
				crmGroup.POST("/backfill", crmAdmin, h.StartCRMBackfill)
				crmGroup.GET("/contacts/:id", crmRead, h.GetCRMContact)
				crmGroup.POST("/contacts/:id/refresh", crmRead, h.RefreshCRMContact)
				crmGroup.POST("/contacts/:id/link", crmWrite, h.LinkCRMContact)
				crmGroup.PATCH("/contacts/:id", crmWrite, h.UpdateCRMContact)
				crmGroup.GET("/lists", m.RequireAccess(models.PermManageContacts, models.APIPermReadCRM), h.ListCRMLists)
				crmGroup.POST("/lists/preview", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.PreviewCRMImport)
				crmGroup.POST("/lists/import", m.RequireAccess(models.PermManageContacts, models.APIPermWriteContacts), h.ImportCRMList)

				crmTasks := crmGroup.Group("/tasks")
				{
					crmTasks.GET("", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.ListCRMTasks)
					crmTasks.POST("", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.CreateCRMTask)
					// Bulk status/priority and bulk delete over a selection: the
					// ids ticked, or the whole current filter. Same scope as
					// the single-task routes they stand in for.
					crmTasks.PATCH("", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.BulkUpdateCRMTasks)
					crmTasks.DELETE("", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.BulkDeleteCRMTasks)
					crmTasks.POST("/search", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.SearchCRMTasks)
					crmTasks.POST("/summary", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.TasksSummary)
					crmTasks.GET("/:id", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.GetCRMTask)
					crmTasks.PATCH("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.UpdateCRMTask)
					crmTasks.DELETE("/:id", m.RequireAccess(models.PermManageContacts, models.APIPermWriteCRM), h.DeleteCRMTask)
				}
			}

			// Teams — group existing org members into named teams (for CRM
			// ownership / routing). Built from members; managed by team managers.
			teamsGroup := protected.Group("/teams")
			teamsGroup.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				teamsGroup.GET("", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.ListTeams)
				teamsGroup.POST("", m.RequireAccess(models.PermManageTeam, models.APIPermWriteCRM), h.CreateTeam)
				teamsGroup.GET("/:id", m.RequireAccess(models.PermViewContacts, models.APIPermReadCRM), h.GetTeam)
				teamsGroup.PATCH("/:id", m.RequireAccess(models.PermManageTeam, models.APIPermWriteCRM), h.UpdateTeam)
				teamsGroup.DELETE("/:id", m.RequireAccess(models.PermManageTeam, models.APIPermWriteCRM), h.DeleteTeam)
				teamsGroup.POST("/:id/members", m.RequireAccess(models.PermManageTeam, models.APIPermWriteCRM), h.AddTeamMember)
				teamsGroup.DELETE("/:id/members/:userId", m.RequireAccess(models.PermManageTeam, models.APIPermWriteCRM), h.RemoveTeamMember)
			}

			// Caller identity. No specific scope: any valid credential (API
			// key, OAuth token, JWT) can resolve who it is and which org it
			// acts on, so integrations can validate a connection and label it.
			protected.GET("/me", h.GetIdentity)

			// Plans and timezones are essentially public reference data — auth
			// gates them only to avoid being scraped. Cheap to expose to keys.
			protected.GET("/plans", h.ListPlans)
			protected.GET("/timezones", h.GetTimezones)

			// Members, roles and invitations, for a session or an API key; no OAuth app holds MANAGE_TEAM.
			// Changing who can get in needs a recent sign-in from a session, and a key acts only while
			// the member who created it still manages the team. Ownership and deletion stay session-only.
			readTeam := m.RequireAccess(0, models.APIPermReadTeam)
			manageTeam := m.RequireAccess(models.PermManageTeam, models.APIPermManageTeam)
			teamKeyHolder := m.RequireKeyHolder(models.PermManageTeam)
			team := protected.Group("/organization")
			team.Use(m.RequireOrganization(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				team.GET("/members", readTeam, h.GetMembers)
				team.POST("/members/invite", manageTeam, teamKeyHolder, middleware.RequireFreshAuth(), h.InviteMember)
				team.PATCH("/members/:id", manageTeam, teamKeyHolder, middleware.RequireFreshAuth(), h.UpdateMemberRole)
				team.DELETE("/members/:id", manageTeam, teamKeyHolder, middleware.RequireFreshAuth(), h.RemoveMember)
				// Resource scope: which campaigns, folders and mailboxes a member's role applies to.
				team.GET("/members/:id/access", manageTeam, teamKeyHolder, h.GetMemberAccess)
				team.PUT("/members/:id/access", manageTeam, teamKeyHolder, middleware.RequireFreshAuth(), h.SetMemberAccess)
				team.GET("/access/suggested-senders", manageTeam, teamKeyHolder, h.SuggestAccessSenders)

				// Custom roles: named permission sets assignable to members.
				team.GET("/roles", readTeam, h.ListOrganizationRoles)
				team.POST("/roles", manageTeam, teamKeyHolder, middleware.RequireFreshAuth(), h.CreateOrganizationRole)
				team.PATCH("/roles/:id", manageTeam, teamKeyHolder, middleware.RequireFreshAuth(), h.UpdateOrganizationRole)
				team.DELETE("/roles/:id", manageTeam, teamKeyHolder, middleware.RequireFreshAuth(), h.DeleteOrganizationRole)

				team.GET("/invitations", manageTeam, teamKeyHolder, h.GetPendingInvitations)
				team.DELETE("/invitations/:id", manageTeam, teamKeyHolder, h.CancelInvitation)
				team.GET("/invitations/:id/link", manageTeam, teamKeyHolder, h.GetInvitationLink)
			}
		}

		// Sensitive routes below — JWT only. Organization governance, billing,
		// websocket bootstrap, danger-zone destructions, and pending invitations
		// all live here. None of these are reachable via an API key.
		{
			org := jwtOnly.Group("/organization")
			org.Use(m.RateLimitMiddleware(models.RateLimitWrite))
			{
				org.POST("", h.CreateOrganization)
				org.GET("", h.GetUserOrganizations)
				org.POST("/switch/:id", h.SwitchOrganization)

				org.GET("/current", h.GetCurrentOrganization)
				// The workspace's own sending posture. Readable by any member:
				// a capped workspace should be able to see that it is capped.
				org.GET("/current/risk", m.RequireOrganization(), h.GetOrganizationRisk)
				org.PATCH("/current", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.UpdateOrganization)
				org.GET("/current/limits", m.RequireOrganization(), h.GetOrganizationLimits)

				org.POST("/transfer-ownership", m.RequireOrganization(), m.RequirePermission(models.PermTransferOwnership), middleware.RequireFreshAuth(), h.TransferOwnership)
				// Owner only (checked in the service): takes the workspace out of its agency.
				org.POST("/agency/leave", m.RequireOrganization(), middleware.RequireFreshAuth(), h.LeaveAgency)

				org.POST("/avatar", m.RequireOrganization(), h.UploadOrganizationAvatar)
				org.DELETE("/avatar", m.RequireOrganization(), h.DeleteOrganizationAvatar)

				// White-label: the workspace's brand on its public pages. Any member reads it for the dashboard chrome.
				org.GET("/brand", m.RequireOrganization(), h.GetWorkspaceBrand)
				org.PUT("/brand", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.UpdateWorkspaceBrand)
				org.DELETE("/brand", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.ResetWorkspaceBrand)
				org.POST("/brand/logo", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.UploadWorkspaceBrandLogo)
				org.DELETE("/brand/logo", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.DeleteWorkspaceBrandLogo)

				// Workspace archives: export the whole organization to a file
				// and import one back, for moving between instances. Every
				// route is owner-only (checked in the handler): an export with
				// credentials is the most sensitive artifact this product
				// produces, and an import rewrites the workspace.
				org.GET("/current/transfer/groups", m.RequireOrganization(), h.GetOrgTransferGroups)
				org.POST("/current/export", m.RequireOrganization(), middleware.RequireFreshAuth(), h.CreateOrgExport)
				org.GET("/current/export", m.RequireOrganization(), h.ListOrgExports)
				org.GET("/current/export/:id", m.RequireOrganization(), h.GetOrgExport)
				org.GET("/current/export/:id/download", m.RequireOrganization(), h.DownloadOrgExport)
				org.DELETE("/current/export/:id", m.RequireOrganization(), h.DeleteOrgExport)
				org.POST("/current/import/preflight", m.RequireOrganization(), h.PreflightOrgImport)
				org.POST("/current/import", m.RequireOrganization(), middleware.RequireFreshAuth(), h.CreateOrgImport)
				org.GET("/current/import", m.RequireOrganization(), h.ListOrgImports)
				org.GET("/current/import/:id", m.RequireOrganization(), h.GetOrgImport)

				org.GET("/current/danger-zone", m.RequireOrganization(), h.GetOrganizationDangerZone)
				org.POST("/current/danger-zone/delete", m.RequireOrganization(), middleware.RequireFreshAuth(), h.ScheduleOrganizationDeletion)
				org.DELETE("/current/danger-zone/delete", m.RequireOrganization(), h.CancelOrganizationDeletion)

				// Customer-facing limit-increase requests. The "current
				// effective" value is computed server-side at submission
				// time so the org/admin can see what the user was looking
				// at when they asked.
				org.POST("/:orgId/limit-requests", h.SubmitLimitIncreaseRequest)
				org.GET("/:orgId/limit-requests", h.ListOrgLimitRequests)
			}

			// Agencies are not one workspace, so these check agency staff rather
			// than an org permission. A session or an agency API key reaches them;
			// a key only its own agency, through the bit each route names, and a
			// route gated with 0 stays session-only.
			agencyRoutes := base.Group("/agency")
			agencyRoutes.Use(m.AgencyAuthMiddleware(), m.ResourceScopeGate(), m.RateLimitMiddleware(models.RateLimitWrite))
			{
				read := middleware.RequireAgencyAccess(models.APIPermAgencyRead)
				clients := middleware.RequireAgencyAccess(models.APIPermAgencyManageClients)
				usage := middleware.RequireAgencyAccess(models.APIPermAgencyReadUsage)
				sessionOnly := middleware.RequireAgencyAccess(0)
				agencyRoutes.GET("", read, h.ListAgencies)
				agencyRoutes.GET("/plans", read, h.ListAgencyPlans)
				agencyRoutes.POST("", sessionOnly, m.IdempotencyMiddleware(), h.CreateAgency)
				agencyRoutes.GET("/:agencyId", read, h.GetAgency)
				agencyRoutes.PATCH("/:agencyId", sessionOnly, h.UpdateAgency)
				agencyRoutes.GET("/:agencyId/members", read, h.ListAgencyStaff)
				agencyRoutes.POST("/:agencyId/members", sessionOnly, middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.AddAgencyStaff)
				agencyRoutes.PATCH("/:agencyId/members/:userId", sessionOnly, middleware.RequireFreshAuth(), h.UpdateAgencyStaff)
				agencyRoutes.DELETE("/:agencyId/members/:userId", sessionOnly, middleware.RequireFreshAuth(), h.RemoveAgencyStaff)
				agencyRoutes.DELETE("/:agencyId/invitations/:invitationId", sessionOnly, h.CancelAgencyInvitation)
				agencyRoutes.GET("/:agencyId/clients", read, h.ListAgencyClients)
				agencyRoutes.POST("/:agencyId/clients", clients, m.IdempotencyMiddleware(), h.CreateAgencyClient)
				agencyRoutes.POST("/:agencyId/clients/attach", clients, middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.AttachAgencyClient)
				agencyRoutes.PATCH("/:agencyId/clients/:orgId", clients, h.UpdateAgencyClient)
				agencyRoutes.DELETE("/:agencyId/clients/:orgId", clients, middleware.RequireFreshAuth(), h.DetachAgencyClient)
				agencyRoutes.GET("/:agencyId/usage", usage, h.GetAgencyUsage)
				agencyRoutes.GET("/:agencyId/ai-balance", usage, h.GetAgencyAIBalance)
				agencyRoutes.POST("/:agencyId/clients/:orgId/ai-balance", middleware.RequireAgencyAccess(models.APIPermAgencyTransferAI), middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.TransferAgencyAIBalance)
				// The agency home and the cross-client inbox read each client through the caller's own membership in it.
				agencyRoutes.GET("/:agencyId/overview", read, h.GetAgencyOverview)
				agencyRoutes.GET("/:agencyId/mailboxes", read, h.ListAgencyMailboxes)
				// Purchased domains and mailboxes across the clients whose mailboxes the caller manages.
				agencyRoutes.GET("/:agencyId/store", middleware.RequireAgencyAccess(models.APIPermAgencyRead|models.APIPermReadStore), h.GetAgencyStore)
				// Client accounts migrated in from another outreach tool; the service checks staff and each client membership.
				migrate := middleware.RequireAgencyAccess(models.APIPermAgencyMigrate)
				agencyRoutes.GET("/:agencyId/migrations/providers", migrate, h.ListToolMigrationProviders)
				agencyRoutes.GET("/:agencyId/migrations", migrate, h.ListAgencyToolMigrations)
				agencyRoutes.POST("/:agencyId/migrations", migrate, m.IdempotencyMiddleware(), h.CreateAgencyToolMigration)
				agencyRoutes.GET("/:agencyId/migrations/:id", migrate, middleware.UUIDParams("id"), h.GetAgencyToolMigration)
				agencyRoutes.POST("/:agencyId/migrations/:id/start", migrate, middleware.UUIDParams("id"), m.IdempotencyMiddleware(), h.StartAgencyToolMigration)
				agencyRoutes.POST("/:agencyId/migrations/:id/cancel", migrate, middleware.UUIDParams("id"), h.CancelAgencyToolMigration)
				agencyRoutes.POST("/:agencyId/migrations/:id/link-senders", migrate, middleware.UUIDParams("id"), h.LinkAgencyToolMigrationSenders)
				agencyRoutes.DELETE("/:agencyId/migrations/:id", migrate, middleware.UUIDParams("id"), h.DismissAgencyToolMigration)
				// Inbox vendor accounts the agency holds once and uses in any client; session-only, they carry keys.
				agencyRoutes.GET("/:agencyId/vendors", sessionOnly, h.ListAgencyVendors)
				agencyRoutes.POST("/:agencyId/vendors", sessionOnly, middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.CreateAgencyVendor)
				agencyRoutes.PATCH("/:agencyId/vendors/:id", sessionOnly, middleware.RequireFreshAuth(), h.UpdateAgencyVendor)
				agencyRoutes.DELETE("/:agencyId/vendors/:id", sessionOnly, middleware.RequireFreshAuth(), h.DeleteAgencyVendor)
				// PUT: naming the same client twice answers with the connection it already has.
				agencyRoutes.PUT("/:agencyId/vendors/:id/clients/:orgId", sessionOnly, h.UseAgencyVendor)
				inbox := middleware.RequireAgencyAccess(models.APIPermAgencyRead | models.APIPermReadUnibox)
				agencyRoutes.GET("/:agencyId/inbox", inbox, h.ListAgencyInbox)
				agencyRoutes.GET("/:agencyId/inbox/thread", inbox, h.GetAgencyInboxThread)
				agencyRoutes.GET("/:agencyId/inbox/messages/:messageId", inbox, h.GetAgencyInboxMessage)
				// Checkout, top-ups and the portal open a browser page, so they stay with a session.
				agencyRoutes.POST("/:agencyId/billing/checkout", sessionOnly, middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.AgencyCheckout)
				agencyRoutes.GET("/:agencyId/billing/change/preview", sessionOnly, h.PreviewAgencyPlanChange)
				agencyRoutes.POST("/:agencyId/billing/change", sessionOnly, middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.ChangeAgencyPlan)
				agencyRoutes.GET("/:agencyId/billing/auto-topup", sessionOnly, h.GetAgencyAutoTopup)
				// Turning it on lets the saved card be charged with nobody present.
				agencyRoutes.PUT("/:agencyId/billing/auto-topup", sessionOnly, middleware.RequireFreshAuth(), h.SetAgencyAutoTopup)
				agencyRoutes.GET("/:agencyId/billing/ai-auto-topup", sessionOnly, h.GetAgencyAIAutoTopup)
				agencyRoutes.PUT("/:agencyId/billing/ai-auto-topup", sessionOnly, middleware.RequireFreshAuth(), h.SetAgencyAIAutoTopup)
				agencyRoutes.POST("/:agencyId/billing/topup", sessionOnly, middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.AgencyTopup)
				agencyRoutes.POST("/:agencyId/billing/ai-topup", sessionOnly, middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.AgencyAITopup)
				agencyRoutes.POST("/:agencyId/billing/portal", sessionOnly, middleware.RequireFreshAuth(), h.AgencyPortal)
				// White-label: the agency's brand and portal domain, inherited by every client workspace.
				agencyRoutes.GET("/:agencyId/brand", read, h.GetAgencyBrand)
				agencyRoutes.PUT("/:agencyId/brand", sessionOnly, h.UpdateAgencyBrand)
				agencyRoutes.POST("/:agencyId/brand/logo", sessionOnly, h.UploadAgencyBrandLogo)
				agencyRoutes.DELETE("/:agencyId/brand/logo", sessionOnly, h.DeleteAgencyBrandLogo)
				agencyRoutes.POST("/:agencyId/brand/icon", sessionOnly, h.UploadAgencyBrandIcon)
				agencyRoutes.DELETE("/:agencyId/brand/icon", sessionOnly, h.DeleteAgencyBrandIcon)
				agencyRoutes.POST("/:agencyId/brand/sign-in-image", sessionOnly, h.UploadAgencyBrandSignInImage)
				agencyRoutes.DELETE("/:agencyId/brand/sign-in-image", sessionOnly, h.DeleteAgencyBrandSignInImage)
				agencyRoutes.PUT("/:agencyId/brand/domain", sessionOnly, h.SetAgencyPortalDomain)
				agencyRoutes.POST("/:agencyId/brand/domain/verify", sessionOnly, h.VerifyAgencyPortalDomain)
				// Agency API keys: owners and admins manage them from a session only.
				agencyRoutes.GET("/:agencyId/api-keys", sessionOnly, h.ListAgencyAPIKeys)
				agencyRoutes.GET("/:agencyId/api-keys/permissions", sessionOnly, h.ListAgencyAPIKeyPermissions)
				agencyRoutes.POST("/:agencyId/api-keys", sessionOnly, middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.CreateAgencyAPIKey)
				agencyRoutes.PATCH("/:agencyId/api-keys/:keyId", sessionOnly, middleware.RequireFreshAuth(), h.UpdateAgencyAPIKey)
				agencyRoutes.DELETE("/:agencyId/api-keys/:keyId", sessionOnly, middleware.RequireFreshAuth(), h.RevokeAgencyAPIKey)
			}

			// Cancel a pending limit request by id (submitter-only). Sits
			// outside the /organization group so the URL doesn't need
			// double-encoding of the org id.
			// Advisor settings are org governance (switching checks off for
			// everyone), so they follow the same JWT-only rule as the rest of
			// org settings. There is no read-scoped API bit that should be able
			// to silence the Advisor for a whole workspace.
			jwtOnly.PATCH("/advisor/settings", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.UpdateAdvisorSettings)

			// Website tracking is privacy governance (consent mode, retention,
			// what the snippet may collect), so it is JWT-only like the other
			// org settings. The rotate is bodyless and idempotent per call.
			jwtOnly.GET("/website-tracking/settings", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.GetWebsiteTrackingSettings)
			jwtOnly.PATCH("/website-tracking/settings", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.UpdateWebsiteTrackingSettings)
			jwtOnly.POST("/website-tracking/settings/rotate-key", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.RotateWebsiteTrackingKey)

			// The agent fix is JWT-only for the same reason the dashboard agent
			// is: it acts as a named member, inside their permissions, and there
			// is no API scope that should let a key spend credits rewriting a
			// workspace's campaigns unattended. The tools it may call are
			// permission-gated again inside the registry.
			jwtOnly.POST("/advisor/recommendations/:id/agent-fix", m.RequireOrganization(),
				m.RequirePermission(models.PermUseAI), m.RateLimitMiddleware(models.RateLimitWrite),
				h.AgentFixAdvisorFinding)

			jwtOnly.DELETE("/limit-requests/:id", h.CancelLimitRequest)

			account := jwtOnly.Group("/me")
			{
				account.GET("/danger-zone", h.GetAccountDangerZone)
				account.POST("/danger-zone/delete", middleware.RequireFreshAuth(), h.ScheduleAccountDeletion)
				account.DELETE("/danger-zone/delete", h.CancelAccountDeletion)

				// A member's own layout of a dashboard list (columns, order,
				// sort) in the current workspace. Personal, so JWT only: an API
				// key has no screen to lay out.
				account.GET("/views/:view", m.RequireOrganization(), h.GetViewPreferences)
				account.PUT("/views/:view", m.RequireOrganization(), h.UpdateViewPreferences)
				account.DELETE("/views/:view", m.RequireOrganization(), h.ResetViewPreferences)
			}

			jwtOnly.GET("/invitations", h.GetMyPendingInvitations)
			jwtOnly.POST("/invitations/accept", h.AcceptInvitation)

			// Websocket bootstrap. The token returned here is single-session.
			jwtOnly.POST("/getaway", h.GenerateWebsocket)

			// Dashboard AI agent (JWT-only; per-user sessions). Each tool the
			// agent runs is gated by the invoking member's org permission bits in
			// the registry, so no extra per-route permission is needed beyond
			// membership. Message/approval runs stream over SSE.
			ai := jwtOnly.Group("/ai")
			ai.Use(m.RequireOrganization())
			{
				// Assistant conversations sit behind the use-AI member
				// permission; admins can revoke a member's AI access without
				// touching the rest of their role.
				useAI := m.RequirePermission(models.PermUseAI)
				ai.POST("/sessions", useAI, h.CreateAgentSession)
				ai.GET("/sessions", useAI, h.ListAgentSessions)
				ai.DELETE("/sessions", useAI, h.ClearAgentSessions)
				ai.DELETE("/sessions/:id", useAI, h.DeleteAgentSession)
				ai.GET("/sessions/:id/messages", useAI, h.AgentSessionMessages)
				ai.POST("/sessions/:id/messages", useAI, h.AgentMessage)
				ai.POST("/sessions/:id/approve", useAI, h.AgentApprove)

				// Workspace "always allow" tool policies, listed and revoked by settings managers.
				ai.GET("/autonomy", m.RequirePermission(models.PermManageSettings), h.AgentAutonomy)
				ai.PUT("/autonomy", m.RequirePermission(models.PermManageSettings), h.SaveAgentAutonomy)
				ai.GET("/tool-policies", m.RequirePermission(models.PermManageSettings), h.ListAIToolPolicies)
				ai.DELETE("/tool-policies/:tool", m.RequirePermission(models.PermManageSettings), h.RevokeAIToolPolicy)

				// Connected MCP servers (external tools). Admin-only; sealing
				// credentials and exposing external tools is a settings action.
				ai.GET("/connections", m.RequirePermission(models.PermManageSettings), h.ListMCPServers)
				ai.POST("/connections", m.RequirePermission(models.PermManageSettings), h.CreateMCPServer)
				ai.PATCH("/connections/:id", m.RequirePermission(models.PermManageSettings), h.UpdateMCPServer)
				ai.DELETE("/connections/:id", m.RequirePermission(models.PermManageSettings), h.DeleteMCPServer)
				ai.POST("/connections/:id/refresh", m.RequirePermission(models.PermManageSettings), h.RefreshMCPServer)
			}

			// Cloud side of the self-hosted warmup pool link: a member approves
			// a code, and the workspace manages its linked instances.
			poolLink := jwtOnly.Group("/pool-link")
			poolLink.Use(m.RateLimitMiddleware(models.RateLimitWrite))
			{
				poolLink.GET("/codes/:code", m.CodeLookupBudget("pool_link"), h.PoolLinkDescribeCode)
				poolLink.POST("/codes/:code/approve", middleware.RequireFreshAuth(), m.CodeLookupBudget("pool_link"), h.PoolLinkApproveCode)
				poolLink.POST("/codes/:code/deny", m.CodeLookupBudget("pool_link"), h.PoolLinkDenyCode)
				// The pool plan is not in the public plan list, so the
				// dashboard has no other way to learn its price or reach a
				// checkout for it.
				poolLink.GET("/offer", h.PoolLinkOffer)
				poolLink.POST("/checkout", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.PoolLinkCheckout)
				poolLink.GET("/instances", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.PoolLinkListInstances)
				poolLink.DELETE("/instances/:id", m.RequireOrganization(), m.RequirePermission(models.PermManageSettings), h.PoolLinkRevokeInstance)
			}

			// Browser half of `warmbly auth login`: a member reviews the code
			// and approves it into one of their workspaces. Session-only, like
			// the pool link approval, because approving mints a credential and
			// an API key must not be able to mint another CLI's key.
			cliAuth := jwtOnly.Group("/auth/cli")
			cliAuth.Use(m.RateLimitMiddleware(models.RateLimitWrite))
			{
				cliAuth.GET("/codes/:code", m.CodeLookupBudget("cli_auth"), h.CLIAuthDescribeCode)
				cliAuth.POST("/codes/:code/approve", middleware.RequireFreshAuth(), m.CodeLookupBudget("cli_auth"), h.CLIAuthApproveCode)
				cliAuth.POST("/codes/:code/deny", m.CodeLookupBudget("cli_auth"), h.CLIAuthDenyCode)
			}
			// The linked instance's own surface, authenticated by its token.
			poolLinkInstance := base.Group("/pool-link/instance")
			poolLinkInstance.Use(m.PoolLinkAuthMiddleware())
			{
				poolLinkInstance.GET("", h.PoolLinkInstanceInfo)
				poolLinkInstance.DELETE("", h.PoolLinkInstanceDisconnect)
				poolLinkInstance.GET("/mailboxes", h.PoolLinkInstanceMailboxes)
				poolLinkInstance.GET("/standing", h.PoolLinkInstanceStanding)
				poolLinkInstance.POST("/analytics/warmup", h.PoolLinkWarmupStats)
				poolLinkInstance.POST("/analytics/warmup/placement", h.PoolLinkWarmupPlacement)
				poolLinkInstance.POST("/mailboxes", h.PoolLinkEnroll)
				poolLinkInstance.POST("/mailboxes/associate-smtp", h.PoolLinkAssociateSMTPIMAP)
				poolLinkInstance.GET("/mailboxes/:remoteId", h.PoolLinkGetMailbox)
				poolLinkInstance.PATCH("/mailboxes/:remoteId", h.PoolLinkPatchMailbox)
				poolLinkInstance.PATCH("/mailboxes/:remoteId/participation", h.PoolLinkPatchMailbox)
				poolLinkInstance.DELETE("/mailboxes/:remoteId", h.PoolLinkUnenroll)
				// Cloud-managed mailboxes: consent on this deployment's OAuth app, brokered tokens.
				poolLinkInstance.POST("/oauth/start", h.PoolLinkOAuthStart)
				poolLinkInstance.POST("/oauth/finish", h.PoolLinkOAuthFinish)
				poolLinkInstance.POST("/oauth/start-correlated", h.PoolLinkOAuthStart)
				poolLinkInstance.POST("/oauth/finish-correlated", h.PoolLinkOAuthFinish)
				poolLinkInstance.POST("/mailboxes/adopt-correlated", h.PoolLinkAdopt)
				poolLinkInstance.GET("/mailboxes/:remoteId/token", h.PoolLinkAccessToken)
				poolLinkInstance.GET("/mailboxes/:remoteId/warmup-tokens/:token", h.PoolLinkVerifyWarmupToken)
				poolLinkInstance.POST("/mailboxes/:remoteId/warmup-deliveries", h.PoolLinkVerifyWarmupDelivery)
				poolLinkInstance.GET("/workspace-mailboxes", h.PoolLinkWorkspaceMailboxes)
				poolLinkInstance.POST("/mailboxes/adopt", h.PoolLinkAdopt)
				// The placement seed panel lent to linked instances.
				poolLinkInstance.GET("/placement/panel", h.PoolLinkPlacementPanel)
				poolLinkInstance.POST("/placement/tests", h.PoolLinkStartPlacement)
				poolLinkInstance.GET("/placement/tests/:testId", h.PoolLinkPlacementVerdicts)
				poolLinkInstance.POST("/placement/tests/:testId/sends", h.PoolLinkPlacementSends)
				// Root redirects served here for the linked instance.
				poolLinkInstance.GET("/redirects", h.PoolLinkListRedirects)
				poolLinkInstance.GET("/redirects/:domain", h.PoolLinkGetRedirect)
				poolLinkInstance.PUT("/redirects/:domain", h.PoolLinkPutRedirect)
				poolLinkInstance.POST("/redirects/:domain/verify", h.PoolLinkVerifyRedirect)
				poolLinkInstance.DELETE("/redirects/:domain", h.PoolLinkDeleteRedirect)
			}

			// Self-hosted side: Settings > Warmbly Cloud, registered on a self-host only.
			// Cloud connections are workspace-scoped; approving their credential sharing still requires an instance administrator.
			if config.SelfHosted() {
				cloudLink := jwtOnly.Group("/cloud-link")
				cloudLink.Use(m.RateLimitMiddleware(models.RateLimitWrite), m.RequireOrganization())
				members := cloudLink.Group("", m.RequirePermission(models.PermManageEmails))
				members.GET("", h.CloudLinkStatus)
				members.GET("/mailboxes", h.CloudLinkMailboxes)
				members.POST("/mailboxes/:id/enroll", h.CloudLinkEnroll)
				members.DELETE("/mailboxes/:id/enroll", h.CloudLinkUnenroll)
				members.POST("/mailboxes/:id/pause", h.CloudLinkPause)
				members.POST("/mailboxes/:id/resume", h.CloudLinkResume)
				members.PATCH("/mailboxes/:id/participation", h.CloudLinkParticipation)
				members.POST("/oauth/start", h.CloudLinkOAuthStart)
				members.POST("/oauth/finish", h.CloudLinkOAuthFinish)
				operator := cloudLink.Group("", m.AdminMiddleware(), middleware.RequireAdminPermission(models.AdminPermManageSettings))
				operator.POST("/connect", h.CloudLinkConnectStart)
				operator.POST("/connect/poll", h.CloudLinkConnectPoll)
				operator.DELETE("", h.CloudLinkDisconnect)
				operator.GET("/workspace-mailboxes", h.CloudLinkWorkspaceMailboxes)
				operator.POST("/workspace-mailboxes/:id/adopt", m.RequirePermission(models.PermManageEmails), h.CloudLinkAdopt)
			}

			subscriptions := jwtOnly.Group("/subscription")
			subscriptions.Use(m.RateLimitMiddleware(models.RateLimitWrite), h.PartnerBillingGate())
			{
				subscriptions.GET("", h.GetSubscription)
				subscriptions.GET("/limits", h.GetSubscriptionLimits)
				subscriptions.GET("/trial", h.GetTrialStatus)
				subscriptions.GET("/features", h.GetFeatureStatus)
				subscriptions.POST("/checkout", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.CreateCheckoutSession)
				subscriptions.GET("/offers", m.RequireOrganization(), h.ListPlanOffers)
				subscriptions.POST("/offers/:planId/checkout", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.PlanOfferCheckout)
				subscriptions.POST("/discount/validate", h.ValidateDiscountCode)
				subscriptions.POST("/portal", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.CreateBillingPortalSession)
				subscriptions.POST("/cancel", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.CancelSubscription)

				subscriptions.POST("/change-plan", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.ChangePlan)
				subscriptions.GET("/preview-change", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.PreviewPlanChange)

				// Premium pool: the paid warmup tier sized per workspace.
				subscriptions.GET("/premium-pool", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.GetPremiumPool)
				subscriptions.GET("/premium-pool/preview", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.PreviewPremiumPool)
				subscriptions.PUT("/premium-pool", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.SetPremiumPool)

				// Promo code redemption history for the current org (better
				// promo visibility on the billing page).
				subscriptions.GET("/discounts", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.ListAppliedDiscounts)

				// AI credits: balance, top-up checkout, transaction log. All
				// manage_billing-gated; purchase fulfillment is webhook-only.
				subscriptions.GET("/credits", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.GetCreditBalance)
				subscriptions.GET("/credits/transactions", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.ListCreditTransactions)
				// AI usage overview + spend controls (limits, alerts, auto top-up).
				subscriptions.GET("/credits/usage", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.GetCreditUsage)
				subscriptions.GET("/credits/settings", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.GetCreditSettings)
				subscriptions.PATCH("/credits/settings", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.UpdateCreditSettings)
				// Balance: add money on the saved card or through Checkout, save a
				// card, automatic reload, invoices. Charging and changing what is
				// charged need a fresh sign-in.
				subscriptions.GET("/balance", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.GetBalance)
				subscriptions.POST("/balance/top-up", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), m.IdempotencyMiddleware(), h.TopUpBalance)
				subscriptions.POST("/balance/checkout", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.CreateBalanceCheckout)
				subscriptions.POST("/balance/payment-method", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.CreatePaymentMethodSetup)
				subscriptions.POST("/balance/setup-intent", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.CreateCardSetupIntent)
				subscriptions.POST("/balance/setup-intent/default", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.AdoptCardSetup)
				subscriptions.PATCH("/balance/auto-reload", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), middleware.RequireFreshAuth(), h.UpdateAutoReload)
				subscriptions.GET("/balance/invoices", m.RequireOrganization(), m.RequirePermission(models.PermManageBilling), h.ListBalanceInvoices)

				subscriptions.POST("/enterprise-inquiry", h.SubmitEnterpriseInquiry)
			}
		}
	}

	// Single versioned mount. No unversioned alias.
	mountPublicAPI(v1)
	// The reseller API: partner keys only, answering 401 until an operator creates a partner.
	h.MountPartnerAPI(v1)
	r.NoRoute(h.NoRoute)

	// Admin routes (requires admin permissions)
	adminRoutes := r.Group("/admin")
	adminRoutes.Use(m.AuthMiddleware(), m.AdminMiddleware())
	{
		adminRoutes.POST("/auth/device/describe", h.AdminDeviceDescribe)
		adminRoutes.GET("/fleet/nodes/:id/logs", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminNodeLogs)
		adminRoutes.GET("/fleet/nodes/:id/broker", middleware.RequireAdminPermission(models.AdminPermViewWorkers), middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminNodeBroker)
		adminRoutes.POST("/auth/device/decide", middleware.RequireFreshAuth(), h.AdminDeviceDecide)
		// Settings → Storage backends (pluggable infrastructure registry)
		// Platform mail diagnostics. A broken relay locks everyone out, so the
		// operator needs to see the SMTP dialogue from inside the panel rather
		// than inferring it from a 500 on the login screen.
		// Instance key rotation status. Read only; rotation itself runs where the keys are stored.
		adminRoutes.GET("/keys/status", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminKeyStatus)
		adminRoutes.GET("/mail/status", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminMailStatus)
		adminRoutes.POST("/mail/test", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminSendTestEmail)

		adminRoutes.GET("/settings/backends", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminListStorageBackends)
		adminRoutes.GET("/settings/backends/active/:kind", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminGetActiveStorageBackend)
		adminRoutes.POST("/settings/backends/:id/activate", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminActivateStorageBackend)

		// Cloud-VM provisioning (Hetzner credentials, provider catalog, templates,
		// jobs, policy) is removed for self-host: outbound IPs belong to the mail
		// provider, so there are no worker VMs to provision. Attach machines you
		// own via the SSH-managed worker path (POST /admin/workers) instead.

		// User Management
		adminRoutes.GET("/users", middleware.RequireAdminPermission(models.AdminPermViewUsers), h.AdminSearchUsers)
		adminRoutes.GET("/users/:id", middleware.RequireAdminPermission(models.AdminPermViewUsers), h.AdminGetUser)
		adminRoutes.GET("/users/:id/preview", middleware.RequireAdminPermission(models.AdminPermViewUsers), h.AdminGetUserPreview)
		// Tester accounts: an account handed to somebody outside the team, with
		// the emailed login code excused because they cannot read this
		// instance's mail. Creating one has its own permission: it mints an
		// account and hands back its password, which is more than any of the
		// other user routes can do.
		adminRoutes.GET("/testers", middleware.RequireAdminPermission(models.AdminPermViewUsers), h.AdminListTesters)
		adminRoutes.POST("/testers", middleware.RequireAdminPermission(models.AdminPermManageTesters), h.AdminCreateTester)
		adminRoutes.POST("/organizations/:id/sample-data", middleware.RequireAdminPermission(models.AdminPermManageTesters), h.AdminSeedTesterWorkspace)
		adminRoutes.DELETE("/testers/:id", middleware.RequireAdminPermission(models.AdminPermManageTesters), h.AdminRevokeTester)
		// A fresh initial password changes who can get in.
		adminRoutes.POST("/testers/:id/password", middleware.RequireAdminPermission(models.AdminPermManageTesters), middleware.RequireFreshAuth(), h.AdminReissueTesterPassword)
		// Removing a sign-in step from an account changes who can get in.
		adminRoutes.PUT("/users/:id/login-code-exempt", middleware.RequireAdminPermission(models.AdminPermManageTesters), middleware.RequireFreshAuth(), h.AdminSetLoginCodeExempt)
		adminRoutes.POST("/users/:id/ban", middleware.RequireAdminPermission(models.AdminPermBanUsers), h.AdminBanUser)
		adminRoutes.POST("/users/:id/unban", middleware.RequireAdminPermission(models.AdminPermBanUsers), h.AdminUnbanUser)
		adminRoutes.GET("/users/:id/bans", middleware.RequireAdminPermission(models.AdminPermViewUsers), h.AdminGetUserBans)
		adminRoutes.GET("/users/:id/campaigns", middleware.RequireAdminPermission(models.AdminPermViewCampaigns), h.AdminGetUserCampaigns)
		adminRoutes.GET("/users/:id/emails", middleware.RequireAdminPermission(models.AdminPermViewUsers), h.AdminGetUserEmails)
		adminRoutes.GET("/users/:id/rate-limits", middleware.RequireAdminPermission(models.AdminPermManageRateLimits), h.AdminGetUserRateLimits)
		adminRoutes.PATCH("/users/:id/rate-limits", middleware.RequireAdminPermission(models.AdminPermManageRateLimits), h.AdminUpdateUserRateLimits)

		// Organization (Workspace) Management
		adminRoutes.GET("/agencies", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListAgencies)
		// Resellers that run managed workspaces through /v1/partner.
		adminRoutes.GET("/partners", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListPartners)
		adminRoutes.GET("/partners/:id", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetPartner)
		adminRoutes.GET("/partners/:id/organizations", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListPartnerOrganizations)
		adminRoutes.POST("/partners", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminCreatePartner)
		adminRoutes.PATCH("/partners/:id", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminUpdatePartner)
		adminRoutes.POST("/partners/:id/webhook-secret", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminRotatePartnerWebhookSecret)
		adminRoutes.PUT("/partners/:id/callback-key", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminSetPartnerCallbackKey)
		adminRoutes.POST("/partners/:id/keys", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminCreatePartnerKey)
		adminRoutes.DELETE("/partners/:id/keys/:keyId", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminRevokePartnerKey)
		adminRoutes.GET("/partners/:id/statements", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminPartnerStatements)
		adminRoutes.GET("/partners/:id/statements/:month", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminPartnerStatement)
		adminRoutes.GET("/agencies/:id", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetAgency)
		// What an operator sets on an agency: a plan held without Stripe, a pool and AI allowance of its own, and credits.
		adminRoutes.POST("/agencies", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminCreateAgency)
		adminRoutes.PUT("/agencies/:id/managed-plan", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminGrantAgencyPlan)
		adminRoutes.DELETE("/agencies/:id/managed-plan", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRevokeAgencyPlan)
		adminRoutes.PUT("/agencies/:id/overrides", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminSetAgencyOverrides)
		adminRoutes.POST("/agencies/:id/pool-credit", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminCreditAgencyPool)
		// Money added to a balance, and a workspace handed to an agency's staff, each take a fresh sign-in.
		adminRoutes.POST("/agencies/:id/ai-credit", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminCreditAgencyAI)
		adminRoutes.POST("/agencies/:id/clients", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminAttachAgencyClient)
		adminRoutes.DELETE("/agencies/:id/clients/:orgId", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminDetachAgencyClient)
		adminRoutes.GET("/organizations", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListOrganizations)
		adminRoutes.GET("/organizations/:id", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetOrganization)
		adminRoutes.GET("/organizations/:id/members", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetOrganizationMembers)
		adminRoutes.GET("/organizations/:id/roles", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetOrganizationRoles)
		adminRoutes.GET("/organizations/:id/agency", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetOrganizationAgency)
		adminRoutes.GET("/organizations/:id/overrides", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetOrgOverrides)
		adminRoutes.PUT("/organizations/:id/overrides", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminUpdateOrgOverrides)
		// A plan granted by an operator rather than Stripe. Same permission as
		// the overrides above: it changes what a workspace is entitled to.
		adminRoutes.GET("/plans", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListPlans)
		adminRoutes.GET("/organizations/:id/managed-plan", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetOrgManagedPlan)
		adminRoutes.PUT("/organizations/:id/managed-plan", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminGrantOrgManagedPlan)
		adminRoutes.DELETE("/organizations/:id/managed-plan", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRevokeOrgManagedPlan)
		adminRoutes.GET("/organizations/:id/plan-offers", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListOrgPlanOffers)
		adminRoutes.PUT("/organizations/:id/plan-offers/:planId", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminPutOrgPlanOffer)
		adminRoutes.DELETE("/organizations/:id/plan-offers/:planId", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminDeleteOrgPlanOffer)

		// Promo codes. The customer-facing half (validate + redeem at
		// checkout) has always existed; this is the operator half that
		// creates one, so a launch offer no longer means an INSERT against
		// production. Codes decide what a workspace is charged, which is the
		// same entitlement story as a managed plan, so they reuse its bits.
		adminRoutes.GET("/discounts", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListDiscounts)
		adminRoutes.POST("/discounts", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminCreateDiscount)
		adminRoutes.GET("/discounts/:id", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetDiscount)
		adminRoutes.PATCH("/discounts/:id", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminUpdateDiscount)
		adminRoutes.DELETE("/discounts/:id", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminDeleteDiscount)
		adminRoutes.GET("/discounts/:id/redemptions", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListDiscountRedemptions)

		// Workspace abuse posture. The customer route withholds the evidence;
		// this is where an operator reads it, pins a decision over it, and
		// lifts one.
		adminRoutes.GET("/organizations/:id/risk", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetOrgRisk)
		adminRoutes.PUT("/organizations/:id/risk", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminSetOrgRiskOverride)
		adminRoutes.DELETE("/organizations/:id/risk", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminClearOrgRiskOverride)
		adminRoutes.DELETE("/organizations/:id/risk/signals/:key", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminClearOrgRiskSignal)

		// Limit-increase request queue. Approval writes the override
		// row via the same SetLimitOverrides path used by direct
		// edits, so granted_by + audit-log story stays unified.
		adminRoutes.GET("/limit-requests", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListLimitRequests)
		adminRoutes.POST("/limit-requests/:id/approve", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminApproveLimitRequest)
		adminRoutes.POST("/limit-requests/:id/reject", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRejectLimitRequest)

		// Community app directory: feature, unfeature or hide a listing
		adminRoutes.GET("/app-listings", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListAppListings)
		adminRoutes.PUT("/app-listings/:id/status", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminSetAppListingStatus)

		// OAuth app moderation and developer blocks
		adminRoutes.GET("/oauth-apps", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListOAuthApps)
		adminRoutes.POST("/oauth-apps/:id/suspend", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminSuspendOAuthApp)
		adminRoutes.POST("/oauth-apps/:id/unsuspend", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminUnsuspendOAuthApp)
		adminRoutes.POST("/oauth-apps/:id/revoke-grants", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRevokeOAuthAppGrants)
		adminRoutes.POST("/oauth-apps/:id/remove-logo", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRemoveOAuthAppLogo)
		adminRoutes.GET("/oauth-developer-blocks", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListOAuthDeveloperBlocks)
		adminRoutes.POST("/oauth-developer-blocks", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminCreateOAuthDeveloperBlock)
		adminRoutes.DELETE("/oauth-developer-blocks/:id", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminDeleteOAuthDeveloperBlock)

		// Admin outreach composer. Reuses ManageOrganizations (the
		// audit story is the same as direct overrides — admin sends
		// a thing on behalf of the platform); a dedicated
		// SendOutreach bit can be carved out later if outreach review
		// becomes its own surface.
		adminRoutes.POST("/outreach", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminSendOutreach)
		adminRoutes.GET("/outreach", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListOutreach)

		// Worker Management
		adminRoutes.GET("/workers", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminListWorkers)
		adminRoutes.GET("/workers/:id", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminGetWorker)
		adminRoutes.PATCH("/workers/:id", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminUpdateWorker)
		adminRoutes.GET("/workers/:id/emails", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminGetWorkerEmails)
		adminRoutes.GET("/workers/:id/stats", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminGetWorkerStats)
		adminRoutes.POST("/workers/:id/reassign", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminReassignEmails)

		// SSH-managed worker lifecycle (admin-driven add / install / restart / logs)
		adminRoutes.PUT("/workers/:id/tags", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminSetWorkerTags)

		// Removed for self-host: reusable AWS credentials + worker profiles
		// (cloud-fleet env templating) and GitHub release auto-roll. Attach and
		// manage machines you own via the SSH worker lifecycle above.

		// Warmup Management
		adminRoutes.GET("/warmup/pools", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminListWarmupPools)
		adminRoutes.GET("/warmup/tiers", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminWarmupTiers)
		adminRoutes.GET("/warmup/health", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminGetWarmupHealthSummary)
		adminRoutes.GET("/warmup/pools/:type/participants", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminGetPoolParticipants)
		adminRoutes.GET("/warmup/blocked", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminListBlockedAccounts)
		adminRoutes.POST("/warmup/block/:accountId", middleware.RequireAdminPermission(models.AdminPermManageWarmupBans), h.AdminBlockAccount)
		adminRoutes.POST("/warmup/unblock/:accountId", middleware.RequireAdminPermission(models.AdminPermManageWarmupBans), h.AdminUnblockAccount)

		// Warmup Appeals
		adminRoutes.GET("/warmup/appeals", middleware.RequireAdminPermission(models.AdminPermReviewAppeals), h.AdminListAppeals)
		adminRoutes.GET("/warmup/appeals/:id", middleware.RequireAdminPermission(models.AdminPermReviewAppeals), h.AdminGetAppeal)
		adminRoutes.POST("/warmup/appeals/:id/approve", middleware.RequireAdminPermission(models.AdminPermReviewAppeals), h.AdminApproveAppeal)
		adminRoutes.POST("/warmup/appeals/:id/reject", middleware.RequireAdminPermission(models.AdminPermReviewAppeals), h.AdminRejectAppeal)

		// Warmup content autopilot. Admins observe the controller and may remove
		// unsafe content or cancel a stuck provider job, but generation volume and
		// scheduling are not manually controlled.
		adminRoutes.GET("/warmup-content/overview", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminWarmupContentOverview)
		adminRoutes.PUT("/warmup-content/settings", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminPutWarmupContentSettings)
		adminRoutes.GET("/warmup-content/conversations", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminListWarmupConversations)
		adminRoutes.GET("/warmup-content/conversations/:id", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminGetWarmupConversation)
		adminRoutes.POST("/warmup-content/conversations/:id/archive", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminArchiveWarmupConversation)
		adminRoutes.POST("/warmup-content/conversations/:id/unarchive", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminUnarchiveWarmupConversation)
		adminRoutes.DELETE("/warmup-content/conversations/:id", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminDeleteWarmupConversation)
		adminRoutes.POST("/warmup-content/jobs/:id/cancel", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminCancelWarmupBatch)
		// Seed inbox-placement testing.
		adminRoutes.GET("/placement/tests", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminListPlacementTests)
		adminRoutes.GET("/placement/tests/:id", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminGetPlacementTest)
		adminRoutes.POST("/placement/tests", middleware.RequireAdminPermission(models.AdminPermManageWarmupBans), h.AdminCreatePlacementTest)
		adminRoutes.GET("/placement/seeds", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminListSeedMailboxes)
		adminRoutes.GET("/placement/seeds/candidates", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminListSeedCandidates)
		adminRoutes.POST("/placement/seeds/:id", middleware.RequireAdminPermission(models.AdminPermManageWarmupBans), h.AdminSetSeedMailbox)

		adminRoutes.GET("/warmup-content/jobs", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminListWarmupGenerationJobs)
		adminRoutes.GET("/warmup-content/jobs/:id", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminGetWarmupGenerationJob)
		adminRoutes.GET("/warmup-content/ab", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminWarmupContentAB)

		// Mailbox admin (cross-org). Reuses ViewUsers since mailboxes
		// are tightly coupled to user/org context; a dedicated bit
		// can be carved later if mailbox-specific actions land.
		adminRoutes.GET("/mailboxes", middleware.RequireAdminPermission(models.AdminPermViewUsers), h.AdminSearchMailboxes)
		// A domain owner asking for every mailbox on their domains to go, across workspaces.
		adminRoutes.POST("/mailboxes/remove", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRemoveMailboxes)

		// Campaign Management
		adminRoutes.GET("/campaigns", middleware.RequireAdminPermission(models.AdminPermViewCampaigns), h.AdminSearchCampaigns)
		adminRoutes.GET("/campaigns/:id", middleware.RequireAdminPermission(models.AdminPermViewCampaigns), h.AdminGetCampaign)
		adminRoutes.POST("/campaigns/:id/stop", middleware.RequireAdminPermission(models.AdminPermStopCampaigns), h.AdminStopCampaign)

		// System status (infrastructure liveness probes)
		adminRoutes.GET("/system/status", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminSystemStatus)

		// Instance: the resolved environment, the setup and health checks, the
		// effective limits, and the small database-backed settings tier. The
		// configuration and limits pages are read-only because the environment
		// is authoritative; settings is the only editable one, and it holds
		// only keys no environment variable owns.
		adminRoutes.GET("/instance/config", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminInstanceConfig)
		adminRoutes.GET("/instance/health", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminInstanceHealth)
		adminRoutes.GET("/instance/monitoring", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminInstanceMonitoring)
		adminRoutes.DELETE("/instance/invitations/expired", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminDeleteExpiredInvitations)
		adminRoutes.GET("/instance/limits", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminInstanceLimits)
		adminRoutes.GET("/instance/settings", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminGetInstanceSettings)
		adminRoutes.PUT("/instance/settings", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminPutInstanceSettings)
		// GraphKit's live wholesale prices and this instance's retail, for the store settings preview.
		adminRoutes.GET("/store/pricing", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminStorePricing)
		// The GraphKit API key the store runs on, when GRAPHKIT_* does not set one. Secrets are write-only.
		adminRoutes.GET("/store/connection", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminGetStoreConnection)
		adminRoutes.PUT("/store/connection", middleware.RequireAdminPermission(models.AdminPermManageSettings), middleware.RequireFreshAuth(), h.AdminPutStoreConnection)
		adminRoutes.POST("/store/connection/test", middleware.RequireAdminPermission(models.AdminPermManageSettings), middleware.RequireFreshAuth(), h.AdminTestStoreConnection)
		adminRoutes.DELETE("/store/connection", middleware.RequireAdminPermission(models.AdminPermManageSettings), middleware.RequireFreshAuth(), h.AdminDeleteStoreConnection)
		adminRoutes.POST("/store/connection/connect", middleware.RequireAdminPermission(models.AdminPermManageSettings), middleware.RequireFreshAuth(), h.AdminStartStoreConnect)
		adminRoutes.POST("/store/connection/connect/complete", middleware.RequireAdminPermission(models.AdminPermManageSettings), middleware.RequireFreshAuth(), h.AdminCompleteStoreConnect)
		// The Store section: instance-wide purchases and health to read, repairs to run. Every action is audited.
		adminRoutes.GET("/store/health", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminStoreHealth)
		adminRoutes.GET("/store/economics", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminStoreEconomics)
		adminRoutes.GET("/store/orders", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListStoreOrders)
		adminRoutes.GET("/store/orders/:id", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetStoreOrder)
		adminRoutes.GET("/store/domains", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListStoreDomains)
		adminRoutes.GET("/store/mailboxes", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListStoreMailboxes)
		adminRoutes.GET("/store/workspaces/:orgId", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetStoreWorkspace)
		adminRoutes.POST("/store/orders/:id/refresh", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRefreshStoreOrder)
		adminRoutes.POST("/store/orders/:id/place", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminPlaceStoreOrder)
		adminRoutes.POST("/store/orders/:id/refund", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRefundStoreOrder)
		adminRoutes.POST("/store/mailboxes/:id/refresh", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRefreshStoreMailbox)
		adminRoutes.POST("/store/mailboxes/:id/connect", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminConnectStoreMailbox)
		adminRoutes.POST("/store/mailboxes/:id/cancel", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminCancelStoreMailbox)
		adminRoutes.POST("/store/mailboxes/:id/resume", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminResumeStoreMailbox)
		adminRoutes.POST("/store/domains/:id/refresh", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRefreshStoreDomain)
		adminRoutes.POST("/store/domains/:id/renew", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRenewStoreDomain)
		adminRoutes.PATCH("/store/domains/:id", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminPatchStoreDomain)
		// Operator notification channels: the channels themselves are part of
		// the settings document above; these two are the event catalog the
		// panel renders and the on-demand delivery probe.
		adminRoutes.GET("/instance/notifications/events", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminNotificationEvents)
		adminRoutes.POST("/instance/notifications/test", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminTestNotificationChannel)
		// Updates: the top-bar indicator polls the state; applying one goes
		// through the host-side updater and restarts this process.
		adminRoutes.GET("/instance/update", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminUpdateState)
		adminRoutes.POST("/instance/update/check", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminUpdateCheck)
		adminRoutes.POST("/instance/update/apply", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminUpdateApply)

		// Analytics Dashboard
		adminRoutes.GET("/analytics/overview", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminGetPlatformOverview)
		adminRoutes.GET("/analytics/trends", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminGetAnalyticsTrends)
		adminRoutes.GET("/analytics/emails/daily", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminGetDailyEmailStats)
		adminRoutes.GET("/analytics/emails/hourly", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminGetHourlyEmailStats)
		adminRoutes.GET("/analytics/users/growth", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminGetUserGrowthStats)

		// Signups by channel and trial conversion, from organization_acquisition.
		adminRoutes.GET("/analytics/acquisition", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminGetAcquisition)

		// Mailbox sync governor: the platform copy of every mailbox's sync
		// state. Actions re-ship the mailbox to its worker so the worker's live
		// copy follows.
		adminRoutes.GET("/sync", middleware.RequireAdminPermission(models.AdminPermViewUsers), h.AdminSearchSync)
		adminRoutes.POST("/sync/:id/clear-throttle", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminSyncClearThrottle)
		adminRoutes.POST("/sync/:id/restart-backfill", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminSyncRestartBackfill)

		// Send outcome loop and task queues.
		adminRoutes.GET("/sends/in-flight", middleware.RequireAdminPermission(models.AdminPermViewCampaigns), h.AdminInFlightSends)
		adminRoutes.GET("/sends/holds", middleware.RequireAdminPermission(models.AdminPermViewCampaigns), h.AdminSendHolds)
		// Lifting a hold lets the mailbox send again, so it takes the same bit as a dead-letter replay.
		adminRoutes.POST("/sends/holds/:id/resolve", middleware.RequireAdminPermission(models.AdminPermStopCampaigns), h.AdminResolveSendHold)
		adminRoutes.GET("/tasks/dead-letters", middleware.RequireAdminPermission(models.AdminPermViewCampaigns), h.AdminListDeadLetters)
		adminRoutes.POST("/tasks/dead-letters/:id/replay", middleware.RequireAdminPermission(models.AdminPermStopCampaigns), h.AdminReplayDeadLetter)
		adminRoutes.GET("/tasks/failures", middleware.RequireAdminPermission(models.AdminPermViewCampaigns), h.AdminRecentTaskFailures)
		adminRoutes.GET("/webhooks/health", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminWebhookHealth)
		adminRoutes.POST("/webhooks/reclaim", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminWebhookReclaim)

		// Scheduled jobs: every background loop on the instance, with "run now".
		adminRoutes.GET("/jobs", middleware.RequireAdminPermission(models.AdminPermViewAnalytics), h.AdminListJobs)
		adminRoutes.POST("/jobs/:name/run", middleware.RequireAdminPermission(models.AdminPermManageSettings), h.AdminRunJob)

		// Fleet placement: capacity per worker, the control loops' decision
		// log, and isolated-egress reservations.
		adminRoutes.GET("/fleet/nodes", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminFleetNodes)
		adminRoutes.POST("/fleet/join-token", middleware.RequireAdminPermission(models.AdminPermManageWorkers), middleware.RequireFreshAuth(), h.AdminFleetIssueJoinToken)
		adminRoutes.PATCH("/fleet/nodes/:id", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminFleetPatchNode)
		adminRoutes.DELETE("/fleet/nodes/:id", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminFleetDeleteNode)
		adminRoutes.GET("/fleet/release", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminFleetRelease)
		adminRoutes.PUT("/fleet/release", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminFleetSetRelease)
		adminRoutes.GET("/fleet/capacity", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminFleetCapacity)
		adminRoutes.GET("/fleet/scale", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminFleetScale)
		adminRoutes.PATCH("/fleet/scale", middleware.RequireAdminPermission(models.AdminPermManageWorkers), middleware.RequireFreshAuth(), h.AdminFleetSetMax)
		adminRoutes.GET("/fleet/decisions", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminFleetDecisions)
		adminRoutes.GET("/fleet/dedicated", middleware.RequireAdminPermission(models.AdminPermViewWorkers), h.AdminFleetDedicated)
		adminRoutes.POST("/fleet/dedicated/:orgId/release", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminFleetReleaseIsolatedEgress)
		adminRoutes.POST("/workers/:id/reserve", middleware.RequireAdminPermission(models.AdminPermManageWorkers), h.AdminFleetReserveWorker)

		// Workspace transfers: the same archive service the owner uses from
		// Settings > Data, driven by the operator for any workspace.
		adminRoutes.GET("/transfers", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListTransfers)
		adminRoutes.GET("/organizations/:id/exports", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListOrgExports)
		adminRoutes.POST("/organizations/:id/exports", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminCreateOrgExport)
		adminRoutes.GET("/organizations/:id/exports/:exportId", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminGetOrgExport)
		adminRoutes.GET("/organizations/:id/exports/:exportId/download", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminDownloadOrgExport)
		adminRoutes.DELETE("/organizations/:id/exports/:exportId", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminDeleteOrgExport)
		adminRoutes.GET("/organizations/:id/imports", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListOrgImports)
		adminRoutes.POST("/organizations/:id/imports/preflight", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminPreflightOrgImport)
		adminRoutes.POST("/organizations/:id/imports", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), middleware.RequireFreshAuth(), h.AdminCreateOrgImport)

		// Per-workspace developer surface: keys and webhook endpoints.
		adminRoutes.GET("/organizations/:id/api-keys", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListOrgAPIKeys)
		adminRoutes.DELETE("/organizations/:id/api-keys/:keyId", middleware.RequireAdminPermission(models.AdminPermManageOrganizations), h.AdminRevokeOrgAPIKey)
		adminRoutes.GET("/organizations/:id/webhooks", middleware.RequireAdminPermission(models.AdminPermViewOrganizations), h.AdminListOrgWebhooks)

		// Warmup block/unblock history.
		adminRoutes.GET("/warmup/actions", middleware.RequireAdminPermission(models.AdminPermViewWarmupPool), h.AdminWarmupActions)

		// Admin Management
		adminRoutes.GET("/admins", middleware.RequireAdminPermission(models.AdminPermGrantAdminAccess), h.AdminListAdmins)
		adminRoutes.POST("/admins/:userId/grant", middleware.RequireAdminPermission(models.AdminPermGrantAdminAccess), middleware.RequireFreshAuth(), h.AdminGrantPermissions)
		adminRoutes.POST("/admins/:userId/revoke", middleware.RequireAdminPermission(models.AdminPermGrantAdminAccess), h.AdminRevokePermissions)

		// Audit Logs
		adminRoutes.GET("/audit-logs", middleware.RequireAdminPermission(models.AdminPermViewAuditLogs), h.AdminSearchAuditLogs)

		// Permission list (for admin UI)
		adminRoutes.GET("/permissions", h.AdminGetPermissionList)
	}

	webhook := r.Group("/webhook")
	webhook.Use(oidcm.Middleware())
	{
		webhook.POST("/campaign", h.HandleCampaignTasks)
		webhook.POST("/email", h.HandleEmailTask)
		webhook.POST("/user-email", h.HandleUserEmailTask)
	}

	// Stripe webhook (no auth - uses signature verification)
	r.POST("/webhook/stripe", h.HandleStripeWebhook)

	h.Router = r
	return r
}

// requestBodyLimit is the byte cap the global middleware puts on a request
// body before any other reader sees it; 0 leaves the cap to the handler.
func requestBodyLimit(r *http.Request) int64 {
	switch {
	case largeUploadRoute(r):
		return 0
	case r.Method == http.MethodPost && r.URL.Path == "/v1/unibox/attachments":
		return attachmenttype.MaxBytes + 1<<20
	}
	return 10 << 20
}

// largeUploadRoute reports the routes whose handlers cap the body themselves
// (maxImportUploadBytes, models.MaxOrgArchiveUploadBytes), so the global cap does not cut them short.
func largeUploadRoute(r *http.Request) bool {
	if r.Method != http.MethodPost {
		return false
	}
	switch r.URL.Path {
	case "/v1/contacts/imports", "/v1/contacts/import/preview", "/v1/contacts/import/commit",
		"/v1/organization/current/import", "/v1/organization/current/import/preflight", "/v1/social/audio":
		return true
	}
	return false
}

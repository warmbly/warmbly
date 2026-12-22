package handler

import (
	"github.com/warmbly/warmbly/internal/app/admin"
	"github.com/warmbly/warmbly/internal/app/admindevice"
	"github.com/warmbly/warmbly/internal/app/adminoutreach"
	"github.com/warmbly/warmbly/internal/app/advanced"
	"github.com/warmbly/warmbly/internal/app/advisor"
	"github.com/warmbly/warmbly/internal/app/agency"
	"github.com/warmbly/warmbly/internal/app/agencyhome"
	"github.com/warmbly/warmbly/internal/app/aiagent"
	"github.com/warmbly/warmbly/internal/app/aitools"
	"github.com/warmbly/warmbly/internal/app/analytics"
	"github.com/warmbly/warmbly/internal/app/apikey"
	"github.com/warmbly/warmbly/internal/app/apollo"
	"github.com/warmbly/warmbly/internal/app/appattest"
	"github.com/warmbly/warmbly/internal/app/appdirectory"
	"github.com/warmbly/warmbly/internal/app/attachmentdownload"
	"github.com/warmbly/warmbly/internal/app/audit"
	"github.com/warmbly/warmbly/internal/app/auth"
	"github.com/warmbly/warmbly/internal/app/balance"
	"github.com/warmbly/warmbly/internal/app/behavior"
	"github.com/warmbly/warmbly/internal/app/bootstrap"
	"github.com/warmbly/warmbly/internal/app/brandkit"
	"github.com/warmbly/warmbly/internal/app/campaign"
	"github.com/warmbly/warmbly/internal/app/clay"
	"github.com/warmbly/warmbly/internal/app/cliauth"
	"github.com/warmbly/warmbly/internal/app/clientreport"
	"github.com/warmbly/warmbly/internal/app/cloudlink"
	"github.com/warmbly/warmbly/internal/app/companyenrich"
	"github.com/warmbly/warmbly/internal/app/compose"
	"github.com/warmbly/warmbly/internal/app/connectlink"
	"github.com/warmbly/warmbly/internal/app/contact"
	"github.com/warmbly/warmbly/internal/app/contactimport"
	"github.com/warmbly/warmbly/internal/app/credits"
	"github.com/warmbly/warmbly/internal/app/crm"
	"github.com/warmbly/warmbly/internal/app/crmmode"
	"github.com/warmbly/warmbly/internal/app/crossorgcopy"
	"github.com/warmbly/warmbly/internal/app/customhost"
	"github.com/warmbly/warmbly/internal/app/dangerzone"
	"github.com/warmbly/warmbly/internal/app/delegation"
	"github.com/warmbly/warmbly/internal/app/discount"
	"github.com/warmbly/warmbly/internal/app/email"
	"github.com/warmbly/warmbly/internal/app/emailsend"
	emailverifyapp "github.com/warmbly/warmbly/internal/app/emailverify"
	"github.com/warmbly/warmbly/internal/app/feature"
	"github.com/warmbly/warmbly/internal/app/fleetnode"
	"github.com/warmbly/warmbly/internal/app/fleetscale"
	"github.com/warmbly/warmbly/internal/app/form"
	"github.com/warmbly/warmbly/internal/app/graphkitworkspace"
	"github.com/warmbly/warmbly/internal/app/group"
	"github.com/warmbly/warmbly/internal/app/hubspot"
	"github.com/warmbly/warmbly/internal/app/instancecheck"
	"github.com/warmbly/warmbly/internal/app/instanceconfig"
	"github.com/warmbly/warmbly/internal/app/instancesettings"
	"github.com/warmbly/warmbly/internal/app/integration"
	"github.com/warmbly/warmbly/internal/app/keystatus"
	"github.com/warmbly/warmbly/internal/app/leadfinder"
	"github.com/warmbly/warmbly/internal/app/leadreview"
	"github.com/warmbly/warmbly/internal/app/leadsync"
	"github.com/warmbly/warmbly/internal/app/mailboxconnect"
	"github.com/warmbly/warmbly/internal/app/mailboximport"
	"github.com/warmbly/warmbly/internal/app/mailpush"
	"github.com/warmbly/warmbly/internal/app/mcp"
	"github.com/warmbly/warmbly/internal/app/monitoring"
	"github.com/warmbly/warmbly/internal/app/nodelogs"
	"github.com/warmbly/warmbly/internal/app/nodescope"
	"github.com/warmbly/warmbly/internal/app/notification"
	"github.com/warmbly/warmbly/internal/app/oauth"
	"github.com/warmbly/warmbly/internal/app/oauthapp"
	"github.com/warmbly/warmbly/internal/app/opsnotify"
	"github.com/warmbly/warmbly/internal/app/organization"
	"github.com/warmbly/warmbly/internal/app/orgrisk"
	"github.com/warmbly/warmbly/internal/app/orgtransfer"
	"github.com/warmbly/warmbly/internal/app/partner"
	"github.com/warmbly/warmbly/internal/app/partners"
	"github.com/warmbly/warmbly/internal/app/passkey"
	"github.com/warmbly/warmbly/internal/app/pipedrive"
	"github.com/warmbly/warmbly/internal/app/placement"
	"github.com/warmbly/warmbly/internal/app/planoffer"
	"github.com/warmbly/warmbly/internal/app/poollink"
	"github.com/warmbly/warmbly/internal/app/portalhandoff"
	"github.com/warmbly/warmbly/internal/app/premiumpool"
	"github.com/warmbly/warmbly/internal/app/ratelimit"
	"github.com/warmbly/warmbly/internal/app/research"
	"github.com/warmbly/warmbly/internal/app/salesforce"
	"github.com/warmbly/warmbly/internal/app/segment"
	"github.com/warmbly/warmbly/internal/app/sendingdomain"
	"github.com/warmbly/warmbly/internal/app/sequence"
	"github.com/warmbly/warmbly/internal/app/skills"
	"github.com/warmbly/warmbly/internal/app/slackapp"
	"github.com/warmbly/warmbly/internal/app/social"
	"github.com/warmbly/warmbly/internal/app/socket"
	"github.com/warmbly/warmbly/internal/app/store"
	"github.com/warmbly/warmbly/internal/app/stripe"
	"github.com/warmbly/warmbly/internal/app/subscription"
	"github.com/warmbly/warmbly/internal/app/sysstatus"
	"github.com/warmbly/warmbly/internal/app/team"
	"github.com/warmbly/warmbly/internal/app/template"
	"github.com/warmbly/warmbly/internal/app/token"
	"github.com/warmbly/warmbly/internal/app/toolmigrate"
	"github.com/warmbly/warmbly/internal/app/trial"
	"github.com/warmbly/warmbly/internal/app/twofa"
	"github.com/warmbly/warmbly/internal/app/tz"
	"github.com/warmbly/warmbly/internal/app/unibox"
	"github.com/warmbly/warmbly/internal/app/unsublink"
	"github.com/warmbly/warmbly/internal/app/updates"
	"github.com/warmbly/warmbly/internal/app/user"
	"github.com/warmbly/warmbly/internal/app/vendorconn"
	"github.com/warmbly/warmbly/internal/app/viewprefs"
	"github.com/warmbly/warmbly/internal/app/warmup"
	"github.com/warmbly/warmbly/internal/app/warmupcontent"
	"github.com/warmbly/warmbly/internal/app/webhook"
	"github.com/warmbly/warmbly/internal/app/websitetracking"
	"github.com/warmbly/warmbly/internal/app/worker"
	"github.com/warmbly/warmbly/internal/infrastructure/eventbus"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/pkg/typesafe"
	"net/http"

	"github.com/warmbly/warmbly/internal/infrastructure/encryptedkeys"
	"github.com/warmbly/warmbly/internal/infrastructure/kms"
	"github.com/warmbly/warmbly/internal/infrastructure/pubsub"
	"github.com/warmbly/warmbly/internal/infrastructure/storage"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/notify"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/tasks"
)

type Handler struct {
	AuthService         auth.AuthService
	PartnerProgram      *partners.Service
	TokenService        token.TokenService
	AttachmentDownloads *attachmentdownload.Signer
	PasskeyService      passkey.Service
	// AppAttestService registers native app keys. Nil when no app id is configured.
	AppAttestService *appattest.Service

	// Native-app social sign-in discovery (GET /auth/providers).
	ExternalAuthProviders models.ExternalAuthProviders

	// Deployment facts served by GET /auth/config so the login screen renders
	// what this backend can actually do instead of guessing. The sign-in
	// provider list is not here: it comes from the auth service, which is what
	// actually holds the configured flows.
	MailDelivers   bool
	PasskeysUsable bool
	// PostHogProxyEnabled registers the /ingest reverse proxy. Off unless
	// PostHogProxyConfigured says this instance uses PostHog.
	PostHogProxyEnabled bool
	MailTransport       string
	// MailTransportRef backs the admin mail diagnostics, which need Preflight
	// and so cannot go through the EmailNotificationService interface.
	MailTransportRef *notify.Transport
	// BootstrapService backs the first-run setup page.
	BootstrapService *bootstrap.Service
	UserService      user.UserService
	EmailService     email.EmailService
	// MailboxImportService runs mailbox imports from files and pasted lists.
	MailboxImportService *mailboximport.Service
	// ContactImportService runs contact file imports in the background.
	ContactImportService *contactimport.Service
	// DelegationService connects whole Google Workspace domains and Microsoft 365 tenants.
	DelegationService *delegation.Service
	// VendorConnService imports mailboxes straight from inbox vendors' APIs.
	VendorConnService *vendorconn.Service
	// SendingDomainService manages tracking hosts and bare-domain redirects per sending domain.
	SendingDomainService *sendingdomain.Service
	CampaignService      campaign.CampaignService
	ContactService       contact.ContactService
	SegmentService       segment.Service
	FormService          form.Service
	// ClientReportService keeps shared client reports and their schedules. Nil-safe.
	ClientReportService clientreport.Service
	// ConnectLinkService backs client connect links; nil answers client_links_unavailable.
	ConnectLinkService *connectlink.Service
	SequenceService    sequence.SequenceService
	UniboxService      unibox.UniboxService

	FolderService   group.GroupService
	TagService      group.GroupService
	CategoryService group.GroupService

	TzService     tz.TzService
	SocketService socket.SocketService
	TasksService  tasks.TasksService
	// LeadReview is the campaign Review tab: readiness, per-lead emails and approvals.
	LeadReview          *leadreview.Service
	NotificationService notification.Service
	TwoFAService        twofa.Service
	// ViewPreferencesService keeps each member's saved list layouts.
	ViewPreferencesService viewprefs.Service

	// New services
	APIKeyService    apikey.APIKeyService
	AnalyticsService analytics.AnalyticsService
	AuditService     audit.AuditService
	RateLimitService ratelimit.RateLimitService

	// Subscription & billing
	SubscriptionService subscription.SubscriptionService
	StripeService       stripe.StripeService
	// PremiumPoolService sells and fills the Premium pool. Nil-safe.
	PremiumPoolService *premiumpool.Service
	DiscountService    discount.DiscountService
	// PlanOfferService holds private plan offers. Nil-safe.
	PlanOfferService planoffer.Service
	// AgencyService runs agencies, their clients and the shared send pool. Nil-safe.
	AgencyService *agency.Service
	// AgencyHomeService reads the agency home and the cross-client inbox. Nil-safe.
	AgencyHomeService *agencyhome.Service
	// AgencyKeyService issues agency API keys. Nil-safe.
	AgencyKeyService *apikey.AgencyKeyService

	// Trial & feature gates
	TrialService       trial.TrialService
	FeatureGateService feature.FeatureGateService
	// MailboxConnectService and MailboxOAuthAppService are the Partnership tools. Nil-safe.
	MailboxConnectService   *mailboxconnect.Service
	MailboxOAuthAppService  oauthapp.Service
	WorkerAssignmentService worker.WorkerAssignmentService

	// Organization & IAM
	OrganizationService organization.OrganizationService
	OrgRiskService      orgrisk.Service

	// CRM
	CRMService crm.CRMService

	// Teams
	TeamService team.TeamService

	// Email send & templates
	TemplateService  template.TemplateService
	EmailSendService emailsend.EmailSendService

	// Compose mailbox picker: scores the org's mailboxes for a recipient
	// (affinity, budget, auth health) and backs auto selection.
	ComposeService compose.Service

	// Admin
	AdminService         admin.AdminService
	AdminOutreachService adminoutreach.Service

	// Fleet. Nodes enrol with the join token and pull everything else; the
	// control plane never reaches into a machine.
	FleetNodes *fleetnode.Service
	// NodeScope binds a worker node's internal calls to its assignment; nil binds nothing.
	NodeScope *nodescope.Service
	// KeyStatusDB is the pool the admin key status scans read through. Nil turns the page off.
	KeyStatusDB       keystatus.DB
	NodeLogs          nodelogs.Store
	BrokerDiagnostics eventbus.EventBus
	WorkerRepo        repository.WorkerRepository
	// UpdatesService backs the admin panel's update indicator and button.
	UpdatesService *updates.Service

	// Notifications
	EmailNotificationService notify.EmailNotificationService

	// Advanced outreach controls
	AdvancedService advanced.Service
	// UnsubscribeLinks verifies the signed tokens on recipient unsubscribe
	// links. Nil when the instance has no public API URL to mint them on.
	UnsubscribeLinks *unsublink.Signer
	// UnsubscribeTickets resolves the short form of those links. Nil means
	// only the self-contained signed tokens are honoured.
	UnsubscribeTickets repository.UnsubscribeLinkRepository

	// Website tracking snippet: settings and the page-view ingest path.
	WebsiteTrackingService websitetracking.Service

	// Pre-send email verification (control-plane SMTP RCPT probe / pluggable
	// paid backend). Drops hard-bouncing addresses before a worker sends.
	EmailVerifyService emailverifyapp.Service

	// Per-mailbox human sending behaviour: the ranges a mailbox rolls its
	// workday from, and the plan it rolled for today. Nil disables the
	// behaviour endpoints (the schedulers then run every mailbox on its fixed
	// cap and gap).
	BehaviorService behavior.Service

	// Warmup health
	WarmupService warmup.Service
	// WarmupFilterTags is each mailbox's opt-in filter tag for the warmup it receives.
	WarmupFilterTags *repository.WarmupFilterTagRepository

	// Warmup routing rules — customer-defined preferences for premium-pool
	// partner selection (e.g. Gmail recipients from Google Workspace senders).
	WarmupRoutingRepo repository.WarmupRoutingRepository

	// Warmup content bank + offline AI generator (admin control/visibility).
	WarmupContentRepo    repository.WarmupContentRepository
	WarmupContentService warmupcontent.Service

	// AI writing assistant + credit ledger.
	CreditService  credits.CreditService
	BalanceService *balance.Service
	// StoreService sells domains and mailboxes; nil or disabled when GraphKit is not configured.
	StoreService             *store.Service
	GraphKitWorkspaceService *graphkitworkspace.Service
	SocialService            *social.Service
	WritingGenerator         generation.WritingGenerator

	// AI provider layer (RunAgent tool-loop backend) + pluggable web search,
	// shared by the dashboard agent, research, automation AI nodes, and the
	// inbox agent. Nil when no LLM provider is configured.
	AIProvider generation.Provider
	// TypeSafe is the shared typed-judgment client. Nil when no key is
	// configured; every endpoint that reads it degrades to its rules-only
	// answer.
	TypeSafe typesafe.Asker
	AISearch generation.SearchClient

	// Router is the backend's own router, which the assistant's API tools call through as the caller.
	Router http.Handler
	// AITools is the shared tool registry the dashboard agent and MCP server
	// run on. Handlers bound to the invoking user's permissions.
	AITools *aitools.Registry
	// AgencyTools are the agency-wide tools an agency API key sees on the MCP server. Nil-safe.
	AgencyTools *aitools.AgencyRegistry
	// ToolMigrations brings data over from other outreach tools. Nil-safe.
	ToolMigrations toolmigrate.API

	// AIAgentService orchestrates the dashboard agent (sessions, SSE runs,
	// approvals, per-iteration credits). Nil when no LLM provider is configured.
	AIAgentService aiagent.Service

	// ResearchService runs the AI contact-research agent (sync + batch).
	ResearchService research.Service

	// SkillsService manages org AI skills (playbooks) and injects them into AI
	// prompts.
	SkillsService skills.Service

	// MCPService manages org-connected MCP servers (external tools).
	MCPService mcp.Service

	// AIDraftRepo stores inbox-agent reply drafts awaiting human review (M10).
	// The draft is created in the consumer; these list/approve/discard handlers
	// read + resolve it. Nil disables the review endpoints.
	AIDraftRepo repository.AIDraftRepository

	// Seed inbox-placement testing.
	PlacementRepo    repository.PlacementRepository
	PlacementService placement.Service

	// Advisor: continuously-evaluated recommendations about deliverability,
	// mailbox config, warmup, campaign performance, copy, and list hygiene.
	// The repository is held alongside the service so a read can cheaply check
	// how stale the findings are before deciding to re-evaluate inline.
	AdvisorService    advisor.Service
	AdvisorRepository repository.AdvisorRepository

	// Customer-facing webhooks (subscribe → HMAC-signed delivery).
	WebhookService webhook.Service

	// Third-party integrations (Calendly, Cal.com, DMARC, Postmaster,
	// SNDS, Cloudflare, GoDaddy, Namecheap, Google Sheets).
	IntegrationService integration.Service
	ContactRepo        repository.ContactRepository

	// SlackService is the Slack app (request URLs and the dashboard's Slack
	// panel). Nil answers slack_not_configured.
	SlackService *slackapp.Service

	// MailPush authenticates provider change notifications and MailPushWaker
	// wakes the worker holding the mailbox. Nil leaves every mailbox polling.
	MailPush      *mailpush.Settings
	MailPushWaker *mailpush.Waker
	// GmailPush authenticates Pub/Sub push requests; nil when Gmail push is not delivered here.
	GmailPush *mailpush.GmailPush

	// HubSpot runs a workspace's CRM on HubSpot when it chooses so. Nil on
	// processes built without it.
	HubSpot *hubspot.Service
	// Pipedrive runs a workspace's CRM on Pipedrive when it chooses so.
	Pipedrive *pipedrive.Service
	// CRMModes routes the CRM mode endpoints to the CRM a workspace runs on.
	CRMModes *crmmode.Registry

	// OAuth 2.1 authorization server (third-party app registration + the
	// authorization-code-with-PKCE flow + bearer-token validation).
	OAuthService *oauth.Service

	// AppDirectoryService is the community app directory (published OAuth apps).
	AppDirectoryService *appdirectory.Service

	// Realtime publisher for handler paths that emit live dashboard events
	// directly (inbound meeting webhooks have no service layer of their own).
	// nil-safe: realtime is a nicety, not a requirement.
	StreamingPublisher *pubsub.StreamingPublisher

	// On-demand Google Sheets -> leads sync. Reuses the google_sheets OAuth
	// connection's token to read sheets and the contact import path to upsert.
	LeadSyncService leadsync.Service

	// SalesforceService is the native Salesforce sync: settings, imports, the
	// activity log and the contact panel.
	SalesforceService *salesforce.Service

	// ApolloService imports Apollo lists and enriches contacts through Apollo.
	ApolloService        *apollo.Service
	CompanyEnrichService *companyenrich.Service
	// ClayService takes rows from Clay tables and sends events back to them.
	ClayService *clay.Service
	// LeadFinderService finds businesses on a map and turns them into contacts.
	LeadFinderService *leadfinder.Service

	// Public websocket URL used by frontend clients
	WebsocketURI string

	// Object storage for user-uploaded artifacts (avatars, etc.).
	Storage storage.Store

	// Encrypted-DEK store. Served to workers over HTTPS at
	// /api/v1/internal/dek/:userID so workers don't need direct Postgres
	// access. Backend processes use Postgres directly; workers use the
	// HTTP-proxy implementation.
	EncryptedKeys encryptedkeys.Store

	// The instance's root of trust, used by /api/v1/internal/dek/decrypt to
	// open a sealed key for a node that holds no KMS credential of its own.
	// Nothing else in the handler layer touches it: application crypto goes
	// through the cipher service.
	KMS kms.Provider

	// Worker messageId -> internal email map, served to workers over HTTPS at
	// /api/v1/internal/email-message-map for the same no-direct-Postgres reason
	// as EncryptedKeys. Backed by Postgres in the backend.
	EmailMessageMap repository.EmailMessageMapRepository

	// Mailbox sync state, read by the dashboard (GET /emails/:id/sync) and by
	// the worker's priority lane over /api/v1/internal/sync/own-conversation.
	EmailSyncState repository.EmailSyncStateRepository
	WarmupDispatch repository.WarmupDispatchRepository
	// GrantRecovery holds refreshed mailbox tokens, still sealed, that a worker could not put on the event bus.
	GrantRecovery repository.GrantRecoveryRepository

	// Click-link store, served to the tracking service over HTTPS at
	// /api/v1/internal/tracked-links/:id (same no-direct-Postgres rule).
	TrackedLinks repository.TrackedLinkRepository

	// InboxTagRepo backs the automatic-tagging review page. Optional: nil when
	// the feature was never configured, and the endpoint says so rather than
	// failing.
	InboxTagRepo repository.InboxTagRepository

	// Verified custom tracking and forms domains, read by the on-demand TLS
	// gate at /tls/authorize so a reverse proxy can obtain a certificate for a
	// hostname that was not known when the instance was installed.
	CustomDomains repository.CustomDomainRepository
	// CustomHosts confines a workspace's custom host to that workspace's forms and tracked links.
	CustomHosts *customhost.Checker
	// BrandService stores workspace and agency brands; its resolver is what public pages show.
	BrandService *brandkit.Service
	// PortalHandoff signs clients in to a portal from the main address; nil answers 404.
	PortalHandoffs *portalhandoff.Service
	// Partners runs the reseller API and managed workspaces; nil answers the partner API with 401.
	Partners *partner.Service
	// CrossOrgCopy copies campaigns and templates into the caller's other workspaces.
	CrossOrgCopy *crossorgcopy.Service

	// Direct repositories used by handlers that don't yet have a
	// service layer (avatars, etc.). Keep narrow and add a service
	// only when business logic accumulates.
	UserRepo       repository.UserRepository
	OrgRepo        repository.OrganizationRepository
	AttachmentRepo repository.AttachmentRepository
	// UniboxAttachmentRepo stores files for unibox replies and agent drafts.
	UniboxAttachmentRepo repository.UniboxAttachmentRepository
	// UniboxAttachmentsEnabled admits new uploads and attachment_ids
	// (UNIBOX_ATTACHMENTS=true). Off, both answer 503 and nothing is stored;
	// drafts already holding files still list them.
	UniboxAttachmentsEnabled bool
	EmailImageRepo           repository.EmailImageRepository
	StorageBackendRepo       repository.StorageBackendRepository
	FleetNodeRepo            repository.FleetNodeRepository
	FleetSettingsRepo        repository.FleetSettingsRepository

	// Danger zone (delayed deletions for orgs & user accounts)
	DangerZoneService dangerzone.Service

	// Workspace archives: export an organization to a portable file and import
	// one back, for moving between instances. Nil disables the endpoints.
	OrgTransferService orgtransfer.Service

	// PoolLinkService (cloud side) and CloudLinkService (self-hosted side) are nil-safe: routes answer 501.
	PoolLinkService  poollink.Service
	CloudLinkService cloudlink.Service

	// Device-code sign-in for the `warmbly` CLI. Nil-safe: routes answer 501.
	CLIAuthService cliauth.Service
	AdminDevice    *admindevice.Service

	// Infrastructure liveness probes for the admin System Status page.
	// Wired in cmd/backend/main.go where the concrete clients live.
	SystemChecker *sysstatus.Checker
	Monitoring    *monitoring.Service

	// Admin operations pages: cross-workspace reads of mailbox sync, the send
	// outcome loop, fleet placement and abuse signals, plus the scheduled job
	// registry every background loop records to. Nil-safe: the endpoints
	// answer 501 when the repository is not wired.
	AdminSyncRepo    repository.AdminSyncRepository
	AdminSendsRepo   repository.AdminSendsRepository
	AdminFleetRepo   repository.AdminFleetRepository
	AdminInsightRepo repository.AdminInsightRepository
	// FleetScale moves the worker Auto Scaling Group's cap; nil unless FLEET_AUTOSCALING_GROUP is set.
	FleetScale *fleetscale.Service
	JobRuns    repository.JobRunRepository
	// WebhookRepo backs the operator's "reclaim stuck deliveries" action.
	WebhookRepo repository.WebhookRepository

	// Operator visibility (admin panel, Instance section).
	//
	// InstanceRuntime carries the facts only boot knows (the resolved CORS
	// list, the WebAuthn RP, the OIDC redirect, the auth policy) so the
	// configuration page shows what the process actually derived. Nil is safe:
	// every resolver falls back to the environment.
	InstanceRuntime *instanceconfig.Runtime
	// InstanceChecks is the setup and health registry. Nil falls back to the
	// environment-only checks, so the page is never blank.
	InstanceChecks *instancecheck.Registry
	// InstanceSettings is the database-backed settings tier. It holds only
	// keys no environment variable owns.
	InstanceSettings instancesettings.Service
	// OpsNotifier delivers instance-wide operator alerts. Nil disables the
	// notification admin surface.
	OpsNotifier opsnotify.Notifier
}

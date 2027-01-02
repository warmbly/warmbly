package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/warmbly/warmbly/internal/app/fleetjoin"
	"github.com/warmbly/warmbly/internal/app/fleetmetrics"
	"github.com/warmbly/warmbly/internal/app/fleetscale"
	"github.com/warmbly/warmbly/internal/app/leadreview"
	"github.com/warmbly/warmbly/internal/app/mailpush"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/MicahParks/keyfunc/v3"
	"github.com/aws/aws-sdk-go-v2/aws"
	awsconf "github.com/aws/aws-sdk-go-v2/config"
	"github.com/google/uuid"
	"github.com/redis/go-redis/v9"
	"github.com/warmbly/warmbly/internal/api"
	"github.com/warmbly/warmbly/internal/api/handler"
	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/app/admin"
	"github.com/warmbly/warmbly/internal/app/adminoutreach"
	"github.com/warmbly/warmbly/internal/app/advanced"
	"github.com/warmbly/warmbly/internal/app/appattest"
	"github.com/warmbly/warmbly/internal/app/attachmentdownload"
	"github.com/warmbly/warmbly/internal/app/unsublink"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/observability/errs"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/warmbly/warmbly/internal/app/admindevice"
	"github.com/warmbly/warmbly/internal/app/advisor"
	"github.com/warmbly/warmbly/internal/app/agency"
	"github.com/warmbly/warmbly/internal/app/agencyhome"
	"github.com/warmbly/warmbly/internal/app/aiagent"
	"github.com/warmbly/warmbly/internal/app/aitools"
	"github.com/warmbly/warmbly/internal/app/analytics"
	"github.com/warmbly/warmbly/internal/app/apikey"
	"github.com/warmbly/warmbly/internal/app/apollo"
	"github.com/warmbly/warmbly/internal/app/appdirectory"
	"github.com/warmbly/warmbly/internal/app/applegrant"
	"github.com/warmbly/warmbly/internal/app/audit"
	"github.com/warmbly/warmbly/internal/app/auth"
	"github.com/warmbly/warmbly/internal/app/balance"
	behaviorapp "github.com/warmbly/warmbly/internal/app/behavior"
	"github.com/warmbly/warmbly/internal/app/bootstrap"
	"github.com/warmbly/warmbly/internal/app/brandkit"
	"github.com/warmbly/warmbly/internal/app/campaign"
	"github.com/warmbly/warmbly/internal/app/cipher"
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
	"github.com/warmbly/warmbly/internal/app/dailythrottle"
	"github.com/warmbly/warmbly/internal/app/dangerzone"
	"github.com/warmbly/warmbly/internal/app/delegation"
	"github.com/warmbly/warmbly/internal/app/discount"
	"github.com/warmbly/warmbly/internal/app/edgehost"
	"github.com/warmbly/warmbly/internal/app/email"
	"github.com/warmbly/warmbly/internal/app/emailsend"
	emailverifyapp "github.com/warmbly/warmbly/internal/app/emailverify"
	"github.com/warmbly/warmbly/internal/app/eventschemas"
	"github.com/warmbly/warmbly/internal/app/feature"
	"github.com/warmbly/warmbly/internal/app/fleet"
	"github.com/warmbly/warmbly/internal/app/fleetnode"
	"github.com/warmbly/warmbly/internal/app/form"
	"github.com/warmbly/warmbly/internal/app/graphkitworkspace"
	"github.com/warmbly/warmbly/internal/app/group"
	"github.com/warmbly/warmbly/internal/app/guardrail"
	"github.com/warmbly/warmbly/internal/app/hubspot"
	idempotencyapp "github.com/warmbly/warmbly/internal/app/idempotency"
	"github.com/warmbly/warmbly/internal/app/inboxagent"
	"github.com/warmbly/warmbly/internal/app/inboxtag"
	"github.com/warmbly/warmbly/internal/app/instancecheck"
	"github.com/warmbly/warmbly/internal/app/instanceconfig"
	"github.com/warmbly/warmbly/internal/app/instancesettings"
	"github.com/warmbly/warmbly/internal/app/integration"
	"github.com/warmbly/warmbly/internal/app/keystatus"
	"github.com/warmbly/warmbly/internal/app/leadfinder"
	"github.com/warmbly/warmbly/internal/app/leadsync"
	"github.com/warmbly/warmbly/internal/app/mailboxavatar"
	"github.com/warmbly/warmbly/internal/app/mailboxconnect"
	"github.com/warmbly/warmbly/internal/app/mailboximport"
	"github.com/warmbly/warmbly/internal/app/mailcred"
	"github.com/warmbly/warmbly/internal/app/mcp"
	"github.com/warmbly/warmbly/internal/app/monitoring"
	"github.com/warmbly/warmbly/internal/app/nativeactions"
	"github.com/warmbly/warmbly/internal/app/nodelogs"
	"github.com/warmbly/warmbly/internal/app/nodescope"
	"github.com/warmbly/warmbly/internal/app/notification"
	"github.com/warmbly/warmbly/internal/app/oauth"
	"github.com/warmbly/warmbly/internal/app/oauthapp"
	"github.com/warmbly/warmbly/internal/app/oidcauth"
	"github.com/warmbly/warmbly/internal/app/opsnotify"
	"github.com/warmbly/warmbly/internal/app/organization"
	orgrisk "github.com/warmbly/warmbly/internal/app/orgrisk"
	"github.com/warmbly/warmbly/internal/app/orgtransfer"
	"github.com/warmbly/warmbly/internal/app/owndomain"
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
	"github.com/warmbly/warmbly/internal/app/referral"
	"github.com/warmbly/warmbly/internal/app/releases"
	"github.com/warmbly/warmbly/internal/app/replyclassify"
	"github.com/warmbly/warmbly/internal/app/research"
	"github.com/warmbly/warmbly/internal/app/salesforce"
	"github.com/warmbly/warmbly/internal/app/segment"
	"github.com/warmbly/warmbly/internal/app/sendingdomain"
	"github.com/warmbly/warmbly/internal/app/sequence"
	"github.com/warmbly/warmbly/internal/app/settings"
	"github.com/warmbly/warmbly/internal/app/skills"
	"github.com/warmbly/warmbly/internal/app/slackapp"
	"github.com/warmbly/warmbly/internal/app/social"
	"github.com/warmbly/warmbly/internal/app/socialauth"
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
	"github.com/warmbly/warmbly/internal/app/updates"
	"github.com/warmbly/warmbly/internal/app/user"
	"github.com/warmbly/warmbly/internal/app/vendorconn"
	"github.com/warmbly/warmbly/internal/app/viewprefs"
	warmupapp "github.com/warmbly/warmbly/internal/app/warmup"
	"github.com/warmbly/warmbly/internal/app/warmupcontent"
	"github.com/warmbly/warmbly/internal/app/webhook"
	"github.com/warmbly/warmbly/internal/app/websitetracking"
	"github.com/warmbly/warmbly/internal/app/worker"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/events"
	"github.com/warmbly/warmbly/internal/infrastructure/apns"
	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/infrastructure/codec"
	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/infrastructure/encryptedkeys"
	"github.com/warmbly/warmbly/internal/infrastructure/eventbus"
	"github.com/warmbly/warmbly/internal/infrastructure/gtasks"
	"github.com/warmbly/warmbly/internal/infrastructure/kafka"
	"github.com/warmbly/warmbly/internal/infrastructure/kms"
	"github.com/warmbly/warmbly/internal/infrastructure/pubsub"
	"github.com/warmbly/warmbly/internal/infrastructure/storage"
	"github.com/warmbly/warmbly/internal/jobrun"
	"github.com/warmbly/warmbly/internal/jobs"
	"github.com/warmbly/warmbly/internal/leader"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/notify"
	"github.com/warmbly/warmbly/internal/observability"
	productanalytics "github.com/warmbly/warmbly/internal/observability/analytics"
	"github.com/warmbly/warmbly/internal/pkg/appleauth"
	"github.com/warmbly/warmbly/internal/pkg/captcha"
	"github.com/warmbly/warmbly/internal/pkg/cfsaas"
	"github.com/warmbly/warmbly/internal/pkg/domainproof"
	"github.com/warmbly/warmbly/internal/pkg/emailverify"
	"github.com/warmbly/warmbly/internal/pkg/encrypt"
	"github.com/warmbly/warmbly/internal/pkg/generation"
	"github.com/warmbly/warmbly/internal/pkg/geo"
	"github.com/warmbly/warmbly/internal/pkg/idtoken"
	"github.com/warmbly/warmbly/internal/pkg/mailhost"
	"github.com/warmbly/warmbly/internal/pkg/mailvendor"
	"github.com/warmbly/warmbly/internal/pkg/servetls"
	"github.com/warmbly/warmbly/internal/pkg/typesafe"
	"github.com/warmbly/warmbly/internal/pkg/webread"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/scheduler"
	"github.com/warmbly/warmbly/internal/tasks"
	"github.com/warmbly/warmbly/internal/tasks/proto"
	"github.com/warmbly/warmbly/internal/tasksched"
	"github.com/warmbly/warmbly/internal/version"
	"golang.org/x/oauth2"
	"golang.org/x/oauth2/google"
)

func main() {
	// Before anything else: refuse to run a networked deployment on the
	// published default secrets. They are in this repository, so they protect
	// nothing, and a forged token signed with the default AUTH_SECRET is
	// accepted by the realtime service.
	insecureDefaultsInUse := checkSecrets()
	checkPortalEdgeToken()

	var addr string
	var ginMode string
	var websocketURI string
	var allowedOrigins []string
	var systemChecker *sysstatus.Checker

	var tzService tz.TzService

	var serviceAccount string
	var keySet keyfunc.Keyfunc
	var tasksWebhookURL string

	var tokenService token.TokenService
	var authService auth.AuthService
	var partnerProgram *partners.Service
	var externalAuthProviders models.ExternalAuthProviders
	var userService user.UserService
	var emailService email.EmailService
	var mailboxImportService *mailboximport.Service
	var contactImportService *contactimport.Service
	var toolMigrationService *toolmigrate.Service
	var toolMigrations toolmigrate.API
	var hubspotService *hubspot.Service
	var pipedriveService *pipedrive.Service
	var crmModes *crmmode.Registry
	var delegationService *delegation.Service
	var vendorConnService *vendorconn.Service
	var sendingDomainService *sendingdomain.Service
	var poolLinkService poollink.Service
	var cloudLinkService cloudlink.Service
	var cliAuthService cliauth.Service
	var campaignService campaign.CampaignService
	var leadReviewService *leadreview.Service
	var analyticsService analytics.AnalyticsService
	var rateLimitService ratelimit.RateLimitService
	var sequenceService sequence.SequenceService
	var contactService contact.ContactService
	var segmentService segment.Service
	var formService form.Service
	var connectLinkService *connectlink.Service
	var clientReportService clientreport.Service
	var websiteTrackingService websitetracking.Service
	var socketService socket.SocketService
	var uniboxService unibox.UniboxService
	var cipherService cipher.CipherService
	var passkeyService passkey.Service
	var appAttestService *appattest.Service
	var encryptedKeys encryptedkeys.Store
	var storageBackendRepo repository.StorageBackendRepository
	var fleetNodeRepo repository.FleetNodeRepository
	var fleetSettingsRepo repository.FleetSettingsRepository
	var fleetNodeService *fleetnode.Service
	var nodeScopeService *nodescope.Service
	var keyStatusDB keystatus.DB
	var tasksService tasks.TasksService
	var advancedService advanced.Service
	var unsubSigner *unsublink.Signer
	var attachmentDownloads *attachmentdownload.Signer
	var warmupContentRepo repository.WarmupContentRepository
	var warmupContentService warmupcontent.Service
	var creditRepository repository.CreditRepository
	var aiSettingsRepository repository.AISettingsRepository
	var creditService credits.CreditService
	var balanceService *balance.Service
	var storeService *store.Service
	var aiDraftRepo repository.AIDraftRepository
	var writingGenerator generation.WritingGenerator
	var aiProvider generation.Provider
	aiServices := handler.AIServices{Models: []string{}, Web: []string{}}
	var aiSearch generation.SearchClient
	var webReader webread.Reader
	var aiToolRegistry *aitools.Registry
	// Set once the partner and store services exist; the AI tools read it per call.
	var aiMailboxLock func(ctx context.Context, orgID, accountID uuid.UUID) *errx.Error
	var aiAgentService aiagent.Service
	var slackService *slackapp.Service
	var researchService research.Service
	var skillsService skills.Service
	var mcpService mcp.Service
	var emailVerifyService emailverifyapp.Service
	var placementRepository repository.PlacementRepository
	var placementService placement.Service
	var advisorRepository repository.AdvisorRepository
	var advisorService advisor.Service

	var folderService group.GroupService
	var tagService group.GroupService
	var categoryService group.GroupService
	var crmService crm.CRMService
	var teamService team.TeamService
	var apiKeyService apikey.APIKeyService
	var agencyKeyService *apikey.AgencyKeyService
	var idempotencyService idempotencyapp.Service

	// New services for trial, feature gates, and worker assignment
	var trialService trial.TrialService
	var featureGateService feature.FeatureGateService
	var workerAssignmentService worker.WorkerAssignmentService
	var subscriptionService subscription.SubscriptionService
	var stripeService stripe.StripeService
	var discountService discount.DiscountService
	var organizationService organization.OrganizationService
	// Private plan offers an operator grants one workspace.
	var planOfferService planoffer.Service
	// The Partnership tools: a workspace's own OAuth apps and the mailbox connect API.
	var mailboxOAuthAppService oauthapp.Service
	var mailboxConnectService *mailboxconnect.Service
	var agencyService *agency.Service
	var agencyHomeService *agencyhome.Service

	// Email send & templates
	var templateService template.TemplateService
	var crossOrgCopyService *crossorgcopy.Service
	var emailSendService emailsend.EmailSendService
	var composeService compose.Service

	// Admin
	var adminService admin.AdminService
	var adminOutreachService adminoutreach.Service
	var dailyThrottleService dailythrottle.Service

	// Worker orchestrator (SSH-driven admin worker lifecycle)
	var workerRepoForHandler repository.WorkerRepository
	var releasesService *releases.Service
	var updatesService *updates.Service

	// Notifications
	var emailNotificationService notify.EmailNotificationService
	// mailTransport is the same sender plus its metadata, kept so the auth
	// config endpoint and admin diagnostics can report what mail is doing.
	var mailTransport *notify.Transport
	// Deployment auth facts resolved during boot and served by /auth/config.
	var authPolicy *config.AuthPolicy
	var passkeysUsable bool
	var bootstrapService *bootstrap.Service
	// oidcLogin is nil unless OIDC_ISSUER_URL is configured.
	var oidcLogin *oidcauth.Service
	// oidcDiscoveryErr keeps a boot-time discovery failure reportable, since it
	// otherwise only ever appeared once in the log.
	var oidcDiscoveryErr string
	// authCache is the same Redis client the services use, hoisted so the
	// middleware handler can reach it for the pre-login per-IP limiter.
	var authCache *cache.Cache
	var adminDevice *admindevice.Service

	// Warmup
	var warmupService warmupapp.Service

	// Per-mailbox human sending behaviour (rolled workday, daily/hourly
	// ceilings, send spacing) — consumed by the schedulers and the dashboard.
	var behaviorService behaviorapp.Service

	// Danger zone (delayed deletions)
	var dangerZoneService dangerzone.Service

	// Workspace archives (export/import between instances)
	var orgTransferService orgtransfer.Service

	// Admin operations pages and the scheduled job registry.
	var (
		adminSyncRepo         repository.AdminSyncRepository
		adminSendsRepo        repository.AdminSendsRepository
		adminFleetRepo        repository.AdminFleetRepository
		fleetScale            *fleetscale.Service
		adminInsightRepo      repository.AdminInsightRepository
		jobRunRepo            repository.JobRunRepository
		webhookRepoForHandler repository.WebhookRepository
	)

	// Organization-wide audit trail
	var auditService audit.AuditService

	// Pub/Sub for realtime streaming
	var streamingPublisher *pubsub.StreamingPublisher
	var mailPushSettings *mailpush.Settings
	var mailPushWaker *mailpush.Waker

	// Surfaced into the handler for avatar uploads and other direct
	// repository / object-storage needs. Declared up here so they
	// survive the config block where they're initialized.
	var s3ForHandler storage.Store
	// The root of trust, surfaced so /api/v1/internal/dek/decrypt can open a
	// sealed key for a node that carries no KMS credential of its own.
	var kmsForHandler kms.Provider
	var emailMessageMapForHandler repository.EmailMessageMapRepository
	var emailSyncStateRepository repository.EmailSyncStateRepository
	var warmupDispatchRepository repository.WarmupDispatchRepository
	var grantRecoveryForHandler repository.GrantRecoveryRepository
	var trackedLinkRepository repository.TrackedLinkRepository
	var inboxTagRepository repository.InboxTagRepository
	var warmupFilterTagRepository *repository.WarmupFilterTagRepository
	var typeSafeClient *typesafe.Client
	var unsubscribeLinkRepository repository.UnsubscribeLinkRepository
	var customDomainRepository repository.CustomDomainRepository
	var customHosts *customhost.Checker
	// brandService resolves workspace and agency brands for every public page.
	var brandService *brandkit.Service
	// A portal session is held to its agency's clients; sign-in on the main address hands a portal its session.
	var portalHandoffService *portalhandoff.Service
	// partnerService runs the reseller API; it does nothing until an operator creates a partner.
	var partnerService *partner.Service
	var portalClients middleware.PortalClients
	// agencyMembers holds keyed requests on agency routes to the agency's staff.
	var agencyMembers middleware.AgencyMembers
	// instanceSettings and the health registry are built after the handler
	// dependencies, so the pool is hoisted out of the connection block.
	var instanceSettings instancesettings.Service
	var premiumPoolService *premiumpool.Service
	// opsNotifier fans instance-wide operator alerts out to the Discord/Slack/
	// webhook/email channels an admin configured. Nil-safe everywhere: a
	// deployment with no channels simply never delivers anything.
	var opsNotifier opsnotify.Notifier
	var instanceChecksDB *pgxpool.Pool
	var monitoringBus eventbus.EventBus
	var userRepoForHandler repository.UserRepository
	var organizationRepoForHandler repository.OrganizationRepository
	var orgRiskService orgrisk.Service
	var warmupRoutingRepoForHandler repository.WarmupRoutingRepository
	var webhookServiceForHandler webhook.Service
	var integrationServiceForHandler integration.Service
	var oauthService *oauth.Service
	var appDirectoryService *appdirectory.Service
	var notificationService notification.Service
	var twofaService twofa.Service
	var viewPreferencesService viewprefs.Service
	var contactRepoForHandler repository.ContactRepository
	var attachmentRepoForHandler repository.AttachmentRepository
	var emailImageRepoForHandler repository.EmailImageRepository
	var leadSyncServiceForHandler leadsync.Service
	var salesforceServiceForHandler *salesforce.Service
	var apolloServiceForHandler *apollo.Service
	var leadFinderServiceForHandler *leadfinder.Service
	var companyEnrichServiceForHandler *companyenrich.Service
	var socialServiceForHandler *social.Service
	var graphKitWorkspaceService *graphkitworkspace.Service
	var clayServiceForHandler *clay.Service
	var postHogProxyEnabled bool

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	serving := make(chan struct{})

	{

		// Load config with env-first approach
		cfg, err := config.NewConfig(ctx)
		if err != nil {
			log.Fatal(err)
		}

		if err := observability.Init(ctx, cfg, "backend"); err != nil {
			log.Fatal(err)
		}

		// The Google service account + OIDC key set only authenticate GCP Cloud
		// Tasks webhook callbacks. Under the default local dispatcher there is no
		// webhook, so skip both — a self-host boot needs no GCP identity and no
		// outbound call to Google's cert endpoint.
		if config.TasksProvider() == "gcloud" {
			serviceAccount, err = cfg.LoadGoogleServiceAccount(ctx)
			if err != nil {
				errs.CaptureFatal(err)
				log.Fatal(err)
			}

			keySet, err = keyfunc.NewDefaultCtx(ctx, []string{"https://www.googleapis.com/oauth2/v3/certs"})
			if err != nil {
				if cfg.Env == "dev" {
					log.Printf("Warning: Failed to fetch Google OIDC keys: %v", err)
				} else {
					errs.CaptureFatal(err)
					log.Fatal(err)
				}
			}
		}

		apiCfg, err := cfg.LoadApiConfig(ctx)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}

		// AWS SDK config, loaded only when an AWS-backed provider is selected
		// (KMS_PROVIDER=aws or BLOB_PROVIDER=s3). A fully-local self-host
		// (local KMS + filesystem blobs) skips this and needs no AWS_REGION or
		// credentials at all.
		var awscfg aws.Config
		if config.AWSNeeded() {
			awscfg, err = awsconf.LoadDefaultConfig(ctx)
			if err != nil {
				errs.CaptureFatal(err)
				log.Fatal(err)
			}
		}

		var masterKey string = "alias/master-key"
		if cfg.Env != "prod" {
			masterKey += "-dev"
		}

		kms, err := kms.FromEnv(ctx, awscfg, masterKey)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}
		kmsForHandler = kms

		geoPath, err := cfg.LoadGeoDBPath(ctx)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}

		// GeoIP is optional everywhere. It only labels session and audit records
		// with a city, so a missing database is a cosmetic loss, not a reason to
		// refuse to start: requiring a MaxMind licence to run APP_ENV=prod made
		// self-hosting depend on an account nobody asked for.
		//
		// Nothing waits for it. The client starts answering Unknown and the
		// database is swapped in when it lands, so a slow mirror costs city
		// labels rather than the deploy's health check.
		geoloc, _ := geo.New("")
		geo.Start(ctx, geoloc, geoPath, cfg.LoadGeoDBURL(ctx))

		s3, err := storage.NewFromEnv(ctx, awscfg, "main")
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}
		// The brokered store asks the control plane to sign each operation, so
		// on the control plane it is asking itself. It also cannot enumerate,
		// which would leave every mailbox erasure stuck with the customer's
		// mail still in the bucket. Refused here rather than discovered later
		// as a queue that never drains.
		//
		// The empty prefix is a safe probe: every real backend refuses it with
		// ErrUnsafePrefix before touching anything, and only the brokered one
		// answers ErrUnsupported.
		if _, err := s3.DeletePrefix(ctx, ""); errors.Is(err, storage.ErrUnsupported) {
			log.Fatal("BLOB_PROVIDER=brokered is for fleet nodes, not the backend: it cannot delete a prefix, so mailbox erasure could never complete. Set s3 or filesystem.")
		}
		s3ForHandler = s3

		primaryDBEndpoint, err := cfg.LoadPrimaryDBEndpoint(ctx)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}

		directDBEndpoint, err := db.DirectEndpoint(primaryDBEndpoint, cfg.LoadPrimaryDBDirectEndpoint(ctx))
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}

		migrationsOnStart := cfg.LoadMigrationsOnStart(ctx)
		if migrationsOnStart {
			log.Println("Running database migrations...")
			if err := db.RunMigrations(directDBEndpoint); err != nil {
				errs.CaptureFatal(err)
				log.Fatal("Failed to run migrations: ", err)
			}
			log.Println("Database migrations completed")
		}
		primaryDB, err := db.NewWithDirect(ctx, primaryDBEndpoint, directDBEndpoint)
		if err == nil {
			keyStatusDB = primaryDB.Pool
		}
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}
		if !migrationsOnStart {
			if err := db.WaitForSchema(ctx, primaryDB); err != nil {
				errs.CaptureFatal(err)
				log.Fatal(err)
			}
		}
		// Once, not per warmup tick: the pools are fixed rows, and their absence
		// (a data-only restore, a manual delete) otherwise fails every tick quietly.
		if n, perr := instancecheck.CountSeededWarmupPools(ctx, primaryDB.Pool); perr == nil && n != 3 {
			errs.CaptureException(fmt.Errorf("warmup pools missing: %d of 3 present; see the warmup_pools_missing health check", n))
			log.Printf("WARNING: only %d of the 3 warmup pools exist; warmup cannot place any mailbox until they are restored", n)
		}

		primaryRedis, err := cfg.LoadPrimaryRedisEndpoint(ctx)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}

		cache, err := cache.New(primaryRedis)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}

		// Realtime event transport, chosen by PUBSUB_ENABLED — the SAME flag the
		// Elixir realtime service reads — so the two sides can never split-brain
		// (publisher on Pub/Sub while the subscriber listens on Redis = all events
		// dropped). PUBSUB_ENABLED=true => Google Pub/Sub (prod); anything else =>
		// Redis bridge (local dev / non-GCP). Exactly one transport is active, so
		// events are never delivered twice.
		if os.Getenv("PUBSUB_ENABLED") == "true" {
			gcpProjectID := os.Getenv("GCP_PROJECT_ID")
			if gcpProjectID == "" {
				log.Fatal("PUBSUB_ENABLED=true requires GCP_PROJECT_ID")
			}
			pubsubClient, err := pubsub.NewClient(ctx, gcpProjectID)
			if err != nil {
				errs.CaptureFatal(err)
				log.Fatal("Failed to initialize Pub/Sub client: ", err)
			}
			// Create the realtime topics + "<topic>-sub" subscriptions if missing,
			// so the Elixir Broadway consumers always have a subscription to read.
			if err := pubsubClient.EnsureRealtimeTopology(ctx); err != nil {
				errs.CaptureFatal(err)
				log.Fatal("Failed to provision Pub/Sub topics/subscriptions: ", err)
			}
			streamingPublisher = pubsub.NewStreamingPublisher(pubsubClient, repository.NewEventAudienceRepository(primaryDB.Pool))
			log.Println("Realtime events published to Google Pub/Sub")
		}
		if streamingPublisher == nil {
			streamingPublisher = pubsub.NewStreamingPublisher(pubsub.NewRedisBus(cache.Client, ""), repository.NewEventAudienceRepository(primaryDB.Pool))
			log.Println("Realtime events bridged over Redis (Pub/Sub disabled)")
		}

		emailCfg, err := cfg.LoadEmailConfig(ctx)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}

		// Resolve the tracking host once at boot so links, the CNAME target
		// customers are shown, and the health probe all agree. Missing is not
		// fatal: mail still sends, it just goes out untracked.
		if trackingHost := cfg.HydrateTrackingHost(ctx); trackingHost != "" {
			log.Printf("Tracking host: %s (custom mailbox tracking domains CNAME to this)", trackingHost)
		} else {
			log.Printf("Warning: TRACKING_DOMAIN is not set, so campaign mail ships with no open pixel and unwrapped links, and no custom tracking domain can verify. Set it to the host serving the tracking service.")
		}

		mailTransport, err = notify.NewTransport(ctx, cfg, emailCfg.EmailName, emailCfg.EmailAddress)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}
		emailNotificationService = mailTransport
		// Dial the relay once at boot. A broken relay used to surface only as a
		// 500 on the login screen, which is the one screen the operator needs
		// when they cannot log in.
		if perr := mailTransport.Preflight(ctx); perr != nil {
			log.Printf("Warning: platform mail preflight FAILED (%s): %v", mailTransport.Description, perr)
			log.Printf("Warning: login codes, password resets and invitations will not be delivered. Under MAIL_TRANSPORT=log no sign-in or signup waits on an emailed code. Reset and invitation links are not logged outside APP_ENV=dev: copy an invitation link from its row under Settings > Members > Pending invitations, and reset a password with `warmblyctl user reset-password --email <address>`.")
		} else {
			log.Printf("Platform mail transport: %s", mailTransport.Description)
		}
		if !mailTransport.Delivers {
			log.Printf("Warning: MAIL_TRANSPORT=log: every platform email is printed here and never delivered, so no sign-in or signup waits on an emailed code. Outside APP_ENV=dev every link's query string and fragment, where reset and invitation tokens travel, is replaced with ?[redacted]: copy an invitation link from its row under Settings > Members > Pending invitations, and reset a password with `warmblyctl user reset-password --email <address>`. Do not use this on a deployment other people can reach.")
		}

		authCfg, err := cfg.LoadAuthConfig(ctx)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}

		// Apple Sign in is optional. Skip it entirely when unconfigured (a
		// self-host without Apple creds); only warn — never fatal — when creds
		// are present but init fails, so Apple simply stays unavailable.
		var appleAuthClient socialauth.AppleCodeExchanger
		if authCfg.AppleAppID != "" || authCfg.AppleKeySecret != "" {
			appleAuthInstance, appleErr := appleauth.New(
				authCfg.AppleAppID,
				authCfg.AppleTeamID,
				authCfg.AppleKeyID,
				authCfg.AppleKeySecret,
			)
			if appleErr != nil {
				log.Printf("Warning: Apple auth initialization failed; Apple sign-in disabled: %v", appleErr)
			} else {
				appleAuthClient = appleAuthInstance
			}
		}

		// Dual readers retain Kafka credentials until its backlog and rollback window close.
		var kafkaBootstrapServers string
		var kafkaSaslConfig *kafka.SASLConfig
		if config.EventBusUsesKafka() {
			kafkaBootstrapServers, err = cfg.LoadKafkaBootstrapServers(ctx)
			if err != nil {
				errs.CaptureFatal(err)
				log.Fatal(err)
			}
			kafkaSaslConfig, err = cfg.LoadKafkaConfigSasl(ctx)
			if err != nil {
				errs.CaptureFatal(err)
				log.Fatal(err)
			}
		}

		codecImpl, err := codec.FromEnv()
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}
		// Register this release's bus schemas before any node publishes them.
		go func() {
			rctx, cancel := context.WithTimeout(ctx, time.Minute)
			defer cancel()
			if err := eventschemas.Register(rctx, codecImpl); err != nil {
				errs.CaptureException(err)
				log.Printf("event schemas: %v", err)
			}
		}()

		bus, err := eventbus.FromEnv(kafkaBootstrapServers, kafkaSaslConfig)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}
		monitoringBus = bus

		// The captcha bypass exists only in dev and only as an explicitly set token; there is no default.
		turnstileBypassToken := ""
		if cfg.Env == "dev" {
			turnstileBypassToken = authCfg.TurnstileBypass
			if turnstileBypassToken != "" && authCfg.TurnstileSecret != "" {
				log.Printf("Warning: TURNSTILE_BYPASS_TOKEN is set alongside a real TURNSTILE_SECRET. Anyone who learns the token skips the captcha entirely.")
			}
		}

		// Captcha is off when CAPTCHA_PROVIDER=none or no TURNSTILE_SECRET is set
		// (a self-host that never configured Cloudflare), so auth endpoints work
		// without a challenge instead of rejecting every request.
		captcha := captcha.NewTurnstileFromConfig(captcha.TurnstileConfig{
			Secret:      authCfg.TurnstileSecret,
			BypassToken: turnstileBypassToken,
			Disabled:    config.CaptchaProvider() == "none",
		})

		userRepostory := repository.NewUserRepostory(primaryDB, kms)
		userRepoForHandler = userRepostory
		authRepostory := repository.NewAuthRepostory(primaryDB)
		tokenRepostory := repository.NewTokenRepostory(primaryDB)
		webauthnRepository := repository.NewWebAuthnRepository(primaryDB)
		credEncrypter, cerr := encrypt.FromEnv()
		if cerr != nil {
			errs.CaptureFatal(cerr)
			log.Fatal("Invalid CREDENTIALS_ENCRYPTION_KEY: ", cerr)
		}
		campaignRepostory := repository.NewCampaignRepostory(primaryDB)
		sequenceRepostory := repository.NewSequenceRepostory(primaryDB)
		contactRepostory := repository.NewContactRepostory(primaryDB)
		attachmentRepoForHandler = repository.NewAttachmentRepository(primaryDB)
		emailImageRepoForHandler = repository.NewEmailImageRepository(primaryDB)
		uniboxRepository := repository.NewUniboxRepository(primaryDB)
		encryptedKeys, err = encryptedkeys.FromEnv(
			encryptedkeys.Deps{DB: primaryDB},
			"postgres",
		)
		emailMessageMapForHandler = repository.NewEmailMessageMapRepository(primaryDB)
		trackedLinkRepository = repository.NewTrackedLinkRepository(primaryDB.Pool)
		inboxTagRepository = repository.NewInboxTagRepository(primaryDB.Pool)
		warmupFilterTagRepository = repository.NewWarmupFilterTagRepository(primaryDB.Pool)
		if key := config.TypeSafeAPIKey(); key != "" {
			// One TypeSafe client for every typed judgment in this process.
			endpoint, err := config.TypeSafeEndpoint()
			if err != nil {
				log.Fatal(err)
			}
			typeSafeClient = typesafe.NewClient(key, typesafe.WithBillingRedis(cache.Client), typesafe.WithEndpoint(endpoint))
		}
		unsubscribeLinkRepository = repository.NewUnsubscribeLinkRepository(primaryDB.Pool)
		customDomainRepository = repository.NewCustomDomainRepository(primaryDB.Pool)
		// One definition of who owns a custom domain: who may verify it and what it serves.
		customHosts = customhost.New(customDomainRepository, domainproof.New(authCfg.DomainProofSecret), nil)
		instanceChecksDB = primaryDB.Pool
		instanceSettings = instancesettings.NewService(instancesettings.NewStore(primaryDB.Pool))
		bootstrapInstanceSettings(ctx, instanceSettings)
		if err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		}
		cipherService = cipher.NewService(kms, cache, encryptedKeys)
		mailboxCredentials, merr := mailcred.FromEnv(credEncrypter, cipherService)
		if merr != nil {
			errs.CaptureFatal(merr)
			log.Fatal(merr)
		}
		credentialDelivery, derr := mailcred.DeliveryModeFromEnv()
		if derr != nil {
			errs.CaptureFatal(derr)
			log.Fatal(derr)
		}
		emailRepostory := repository.NewEmailRepositoryWithSealer(primaryDB, mailboxCredentials)
		grantRecoveryForHandler = repository.NewGrantRecoveryRepository(primaryDB, mailboxCredentials)

		folderRepostory := repository.NewGroupRepostory(primaryDB, models.Folders)
		tagRepostory := repository.NewGroupRepostory(primaryDB, models.Tags)
		categoryRepostory := repository.NewGroupRepostory(primaryDB, models.Categories)

		// New repositories for subscription & worker management
		subscriptionRepository := repository.NewSubscriptionRepository(primaryDB.Pool)
		// Behind a transaction pooler the Premium pool lock waits on Stripe from a direct session, never on a pooled connection.
		if locks, err := primaryDB.SessionLocks(); err != nil {
			errs.CaptureFatal(err)
			log.Fatal(err)
		} else if locks != nil {
			subscriptionRepository.(repository.SessionLocker).UseSessionLocks(locks)
		}
		planRepository := repository.NewPlanRepository(primaryDB.Pool)

		// Admin + discount management. Constructed before the Stripe service:
		// the Stripe service depends on the discount service (to validate codes
		// and record redemptions at checkout), and the discount service audits
		// management actions through the admin service.
		adminRepository := repository.NewAdminRepository(primaryDB.Pool)
		campaignLogRepository := repository.NewCampaignLogRepository(primaryDB)
		adminService = admin.NewService(adminRepository, campaignLogRepository)
		discountCodeRepository := repository.NewDiscountCodeRepository(primaryDB.Pool)
		discountRedemptionRepository := repository.NewDiscountRedemptionRepository(primaryDB.Pool)
		discountService = discount.NewService(discountCodeRepository, discountRedemptionRepository, planRepository, adminService)
		workerRepository := repository.NewWorkerRepository(primaryDB.Pool)
		organizationRepository := repository.NewOrganizationRepository(primaryDB.Pool)
		organizationRepoForHandler = organizationRepository
		taskRepository := repository.NewTaskRepository(primaryDB.Pool)
		warmupDispatchRepository = taskRepository.(repository.WarmupDispatchRepository)
		apiKeyRepository := repository.NewAPIKeyRepository(primaryDB)
		idempotencyService = idempotencyapp.NewService(primaryDB.Pool)
		crmRepository := repository.NewCRMRepository(primaryDB.Pool)
		advancedRepository := repository.NewAdvancedOutreachRepository(primaryDB.Pool)
		campaignAudienceRepository := repository.NewCampaignAudienceRepository(primaryDB)
		orgRiskRepository := repository.NewOrgRiskRepository(primaryDB)
		orgRiskService = orgrisk.NewService(orgRiskRepository)
		templateRepository := repository.NewTemplateRepository(primaryDB.Pool)
		warmupRepository := repository.NewWarmupRepository(primaryDB.Pool)
		warmupRoutingRepository := repository.NewWarmupRoutingRepository(primaryDB.Pool)
		warmupRoutingRepoForHandler = warmupRoutingRepository

		warmupContentRepo = repository.NewWarmupContentRepository(primaryDB.Pool)

		// AI provider layer. AI_PROVIDER picks a preset (openai/openrouter/groq/
		// ollama/anthropic/custom) that fills in the base URL + free default; the
		// AI_* vars supply the key/model/endpoint. Pluggable web search
		// (Serper/SearXNG) backs search_web.
		aiProviderName := strings.ToLower(strings.TrimSpace(cfg.GetStringOptional(ctx, "AI_PROVIDER", "ai_provider", "")))
		aiKey := cfg.GetSecretOptional(ctx, "AI_API_KEY", "ai_api_key", "")
		aiSearch = generation.SearchFromConfig(cfg.Lookup(ctx))
		// Reader services (Crawl4AI, Jina Reader, DDGS) fetch pages a site turned
		// a direct visit away from, for the lead finder and fetch_url.
		webReader = webread.FromConfig(cfg.Lookup(ctx))
		aiSettings := generation.ProviderSettings{
			Provider:   aiProviderName,
			APIKey:     aiKey,
			BaseURL:    cfg.GetStringOptional(ctx, "AI_BASE_URL", "ai_base_url", ""),
			Model:      cfg.GetStringOptional(ctx, "AI_MODEL", "ai_model", ""),
			ModelTrial: cfg.GetStringOptional(ctx, "AI_MODEL_TRIAL", "ai_model_trial", ""),
			ModelPaid:  cfg.GetStringOptional(ctx, "AI_MODEL_PAID", "ai_model_paid", ""),
			Free:       cfg.GetBoolPtr(ctx, "AI_FREE", "ai_free"),
			Search:     aiSearch,
		}
		if cfgAI, rerr := generation.Resolve(aiSettings); rerr != nil {
			log.Printf("AI provider misconfigured, AI features disabled: %v", rerr)
		} else if provider, perr := generation.NewProvider(cfgAI); perr == nil {
			aiProvider = provider
			if name := generation.ModelServiceName(aiSettings); name != "" {
				aiServices.Models = append(aiServices.Models, name)
			}
			if wg, ok := provider.(generation.WritingGenerator); ok {
				writingGenerator = wg
			} else if cfgAI.AnthropicAPIKey != "" {
				writingGenerator = generation.NewAnthropicClient(cfgAI)
			}
		}

		if typeSafeClient != nil {
			aiServices.Models = append(aiServices.Models, "TypeSafe")
		}
		aiServices.Web = generation.WebServiceNames(
			cfg.GetStringOptional(ctx, "SEARCH_PROVIDER", "search/provider", ""),
			cfg.GetStringOptional(ctx, "WEB_READER", "web_reader/providers", ""))

		// Warmup content bank + offline AI generator. The generator rides OpenAI's
		// Batch API specifically, so it only runs when the selected provider is
		// OpenAI itself; otherwise new threads wait for fresh approved content.
		var generationClient *generation.GenerationClient
		if (aiProviderName == "" || aiProviderName == "openai") && aiKey != "" {
			generationClient = generation.NewClient(aiKey)
		}
		warmupContentService = warmupcontent.NewService(warmupContentRepo, generationClient)
		if typeSafeClient != nil {
			// Generated warmup threads are judged for pitches and filler before
			// entering the bank.
			warmupContentService.WireJudge(typeSafeClient)
		}

		creditRepository = repository.NewCreditRepository(primaryDB)
		savedCardChargeRepository := repository.NewSavedCardChargeRepository(primaryDB)
		aiSettingsRepository = repository.NewAISettingsRepository(primaryDB)
		creditService = credits.NewService(creditRepository, aiSettingsRepository, instanceSettings, cache)
		webhookRepository := repository.NewWebhookRepositorySealed(primaryDB.Pool, credEncrypter)
		webhookService := webhook.NewService(webhookRepository)
		webhookServiceForHandler = webhookService
		webhookRepoForHandler = webhookRepository

		// Every background loop in this process records to scheduled_job_runs
		// from here on, and the admin panel can ask any of them to run now.
		jobRunRepo = repository.NewJobRunRepository(primaryDB)
		jobrun.Configure(jobRunRepo, "backend")
		adminSyncRepo = repository.NewAdminSyncRepository(primaryDB)
		adminSendsRepo = repository.NewAdminSendsRepository(primaryDB)
		adminFleetRepo = repository.NewAdminFleetRepository(primaryDB)
		adminInsightRepo = repository.NewAdminInsightRepository(primaryDB)

		integrationRepository := repository.NewIntegrationRepository(primaryDB.Pool)
		// OAuth 2.1 authorization server (third-party app registration + token flow).
		oauthRepository := repository.NewOAuthRepositorySealed(primaryDB.Pool, credEncrypter)
		oauthService = oauth.NewService(oauthRepository, cache)
		// Enforce the per-app webhook-domain allowlist on app-scoped endpoints (at
		// write time, and re-checked at delivery time via the worker below).
		webhookService.WireAppDomainResolver(oauthService.AllowedWebhookDomains)
		// Materialize per-org webhook endpoints when an app is authorized/revoked or
		// its webhook config changes (the app-level subscription model).
		oauthService.WireWebhookSync(webhookRepository)
		// Community app directory: published OAuth apps, reviewed before discovery.
		appDirectoryRepo := repository.NewAppDirectoryRepository(primaryDB.Pool)
		oauthService.WireListingGuard(appDirectoryRepo)
		oauthService.WireAdmin(repository.NewOAuthAdminRepository(primaryDB.Pool))
		appDirectoryService = appdirectory.NewService(appDirectoryRepo, oauthRepository)
		// integrationServiceForHandler is constructed after cipherService below —
		// OAuth/secret sealing depends on the envelope-encryption service.
		contactRepoForHandler = contactRepostory

		// Drain the webhook delivery queue in-process. Multiple replicas are
		// safe because ClaimDueDeliveries uses SELECT … FOR UPDATE SKIP LOCKED.
		// Cache enables the per-endpoint delivery rate limit; AppDomains re-checks
		// app-scoped endpoint hosts at delivery time.
		webhookWorker := webhook.NewDeliveryWorker(webhookRepository, webhook.DeliveryWorkerOptions{
			Cache:      cache,
			AppDomains: oauthService.AllowedWebhookDomains,
		})
		// An enqueue in any process wakes the worker, so an idle queue's slower poll never delays a delivery.
		go webhookWorker.Listen(ctx, primaryDB.ConnectSession)
		go webhookWorker.Run(ctx)
		campaignProgressRepository := repository.NewCampaignProgressRepository(primaryDB.Pool)
		warmupService = warmupapp.NewService(warmupRepository)
		// Fan out warmup health transitions to customer webhooks.
		warmupService.WireWebhooks(webhookService, emailRepostory)

		tzService = tz.NewService()

		// Initialize new services for trial, feature gates, and worker assignment.
		// The trial service seeds the free plan's monthly AI-credit allowance at
		// trial start (planRepo + creditService, both already constructed above).
		trialService = trial.NewService(subscriptionRepository, planRepository, creditService)
		featureGateService = feature.NewService(subscriptionRepository, planRepository)
		// An approved daily-send increase must raise what is enforced, not
		// only what the dashboard shows.
		if g, ok := featureGateService.(interface {
			WireLimitOverrides(feature.LimitOverrideReader)
		}); ok {
			g.WireLimitOverrides(organizationRepository)
		}
		// Mailboxes bought in the store keep their inbox when the plan lapses.
		featureGateService = feature.WithPurchasedMailboxes(featureGateService, feature.StoreMailboxes{Repo: repository.NewStoreRepository(primaryDB)})
		workerAssignmentService = worker.NewAssignmentService(workerRepository, subscriptionRepository, planRepository)
		subscriptionService = subscription.NewService(subscriptionRepository, planRepository)
		planOfferService = planoffer.New(repository.NewPlanOfferRepository(primaryDB.Pool), planRepository)
		// dailyThrottleService needs the cache that's constructed
		// earlier in main; instantiate up here so org create can use it.
		if dailyThrottleService == nil {
			dailyThrottleService = dailythrottle.NewService(cache)
		}
		organizationService = organization.NewService(organizationRepository, subscriptionRepository, userRepostory, planRepository, dailyThrottleService)
		// Every workspace gets its inbox labels the moment it exists, so the
		// premade views in the inbox work before the first message arrives.
		organizationService.WireWorkspaceSeeder(inboxtag.SeedLabels(repository.NewTagCategoryStore(primaryDB.Pool)))

		// Plan-based webhook/integration fan-out throttle. The cap scales with
		// the org's effective mailbox allowance (see WebhookDispatchLimit) so a
		// campaign "notify" action can't flood a customer's endpoints. Wired here
		// now that organizationService exists; the resolved cap is cached so this
		// resolver is not hit on every dispatched event.
		webhookServiceForHandler.WireThrottle(cache, organizationService.WebhookDispatchLimit)

		// Billing. Default (BILLING_PROVIDER=none, the self-host default): a no-op
		// Stripe service so the backend boots with no Stripe keys and every
		// feature is unlocked by the feature gate. BILLING_PROVIDER=stripe wires
		// the real Stripe integration (keys required).
		if config.BillingProvider() == "stripe" {
			stripeCfg, err := cfg.LoadStripeConfig(ctx)
			if err != nil {
				errs.CaptureFatal(err)
				log.Fatal(err)
			}
			stripeService = stripe.NewService(stripeCfg, subscriptionRepository, planRepository, workerAssignmentService, discountService, savedCardChargeRepository)
		} else {
			stripeService = stripe.NewDisabledService()
		}
		var premiumPoolBilling premiumpool.Billing
		if config.BillingProvider() == "stripe" {
			premiumPoolBilling = stripeService
		}
		premiumPoolService = premiumpool.NewService(repository.NewPremiumPoolRepository(primaryDB.Pool), subscriptionRepository, planRepository, instanceSettings, premiumPoolBilling)

		tokenService = token.NewService(primaryDB, tokenRepostory, cache, geoloc, authCfg.AuthSecret)
		if os.Getenv("CAMPAIGN_ATTACHMENT_DOWNLOAD_PROXY") == "true" {
			attachmentDownloads = attachmentdownload.New(authCfg.AuthSecret)
		}
		adminDevice = admindevice.New(cache, tokenService, oauthPublicBaseURL(apiCfg.Hostname), authCfg.AuthSecret)
		// A revoked session takes the user's open sockets with it.
		if streamingPublisher != nil {
			tokenService.WireRevocationPublisher(streamingPublisher)
		}
		userService = user.NewService(userRepostory, cache)

		// A removed member's sessions and app authorizations end with the membership, on every removal path.
		organizationService.WireMemberRemoval(func(ctx context.Context, orgID, userID uuid.UUID) error {
			if xerr := tokenService.LeaveOrganization(ctx, userID, orgID); xerr != nil {
				return xerr
			}
			return nil
		})
		organizationService.WireMemberRemoval(oauthService.RevokeMemberGrants)

		// Agencies: staff mirrored into client workspaces, the shared send pool and agency billing.
		agencyService = agency.NewService(repository.NewAgencyRepository(primaryDB.Pool), organizationService, userRepostory, subscriptionRepository, planRepository)
		agencyService.WireMemberRemoval(func(ctx context.Context, orgID, userID uuid.UUID) error {
			if xerr := tokenService.LeaveOrganization(ctx, userID, orgID); xerr != nil {
				return xerr
			}
			return nil
		})
		agencyService.WireMemberRemoval(oauthService.RevokeMemberGrants)
		agencyService.WireAIBalance(repository.NewAgencyAIRepository(primaryDB), creditService != nil && !creditService.Unmetered())
		// A charge that drew on an agency's shared AI balance checks its automatic top-up at once.
		if hook, ok := creditService.(interface{ SetAgencyMonitor(func(uuid.UUID)) }); ok {
			hook.SetAgencyMonitor(agencyService.OnAgencyAISpend)
		}
		if workerAssignmentService != nil {
			agencyService.WireIsolatedEgress(workerAssignmentService)
		}
		if g, ok := featureGateService.(interface{ WireAgencyPool(feature.AgencyPool) }); ok {
			g.WireAgencyPool(agencyService)
		}
		if o, ok := organizationService.(interface{ WireAgencyPool(feature.AgencyPool) }); ok {
			o.WireAgencyPool(agencyService)
		}
		if w, ok := stripeService.(interface{ WireAgency(stripe.AgencyWebhooks) }); ok {
			w.WireAgency(agencyService)
		}
		go jobrun.Loop(ctx, "agency_sync", 10*time.Minute, false, agencyService.Sweep)

		// A login ban has to end the sessions the person already holds, or it
		// does nothing until their tokens expire twelve hours later. Wired here
		// rather than at construction because the admin service is built before
		// the token service exists.
		if withRevoker, ok := adminService.(interface {
			WithSessionRevoker(admin.SessionRevoker)
		}); ok && adminService != nil {
			withRevoker.WithSessionRevoker(tokenService)
		}

		// Organization-wide audit trail (who did what, when, from where).
		auditRepository := repository.NewAuditRepository(primaryDB.Pool)
		auditService = audit.NewService(auditRepository, streamingPublisher)
		// Transitions ride the audit spine, so a posture change reaches every
		// teammate's dashboard without a bespoke emit site. Wired here rather
		// than at construction because the audit service does not exist yet.
		if aware, ok := orgRiskService.(orgrisk.AuditAware); ok && orgRiskService != nil {
			aware.WireAudit(auditService)
		}
		// Bridge audited mutations to typed customer webhooks (campaign/contact/
		// template/CRM/team/role/settings/subscription .created/.updated/.deleted).
		auditService.WireWebhookDispatcher(webhookService)
		// Grant revocations no member asked for (refresh reuse, the app itself) reach the activity log.
		if oauthService != nil {
			oauthService.WireAudit(auditService)
		}

		// Wire AI-credit grants into the Stripe webhook flow: monthly allowance
		// reset on invoice.paid and top-up fulfillment on checkout.session.completed
		// (mode=payment). The audit logger fires AUDIT_CREATED so teammates' credit
		// views refresh live via the spine.
		stripeService.WireCredits(creditService, auditService)

		// Balance: after every fresh debit it sends the low and empty balance
		// notices and starts an automatic reload on the saved card. Runs
		// detached so charges are never slowed; a sweep resumes retries.
		balanceService = balance.New(creditService, aiSettingsRepository, savedCardChargeRepository, subscriptionRepository,
			stripeService, cache, streamingPublisher, nil, auditService)
		creditService.SetMonitor(balanceService.OnBalanceChanged)
		stripeService.WireBalance(balanceService)

		authService = auth.NewService(
			authRepostory,
			cache,
			captcha,
			tokenService,
			emailNotificationService,
			trialService,
			organizationService,
			userRepostory,
			userService,
		)
		// Signup findings are filed on the new workspace's posture. A signup
		// signal alone can only reach `watch`, which changes nothing.
		if aware, ok := authService.(auth.OrgRiskAware); ok && orgRiskService != nil {
			aware.WireOrgRisk(orgRiskService)
		}
		// Sign-in anomaly detection. Without a geo database every sign-in is
		// simply unjudged, which is the safe direction.
		if aware, ok := authService.(auth.LoginRiskAware); ok {
			aware.WireLoginRisk(repository.NewLoginHistoryRepository(primaryDB), geoloc)
		}
		// TOTP 2FA: the secret is sealed with a server-wide key (the per-user DEK
		// is unreachable at login time). Wire the challenger into auth so the login
		// gate can issue a pending challenge.
		var twoFAReadKeys [][32]byte
		for _, secret := range authCfg.TwoFAReadSecrets {
			twoFAReadKeys = append(twoFAReadKeys, twofa.DeriveKey(secret))
		}
		twofaService = twofa.NewService(repository.NewTOTPRepository(primaryDB.Pool), userRepostory, tokenService, cache, twofa.DeriveKey(authCfg.TwoFASecret), twoFAReadKeys...)
		authService.WireTwoFA(twofaService)
		// The native app proves itself with App Attest where a browser solves Turnstile.
		appAttestService = appattest.New(repository.NewAppAttestRepository(primaryDB.Pool), cache, appattest.Config{
			AppIDs:           authCfg.AppAttestAppIDs,
			AllowDevelopment: authCfg.AppAttestAllowDevelopment,
		})
		authService.WireAppAttest(appAttestService)

		// Deployment-level auth policy: whether an emailed code gates a login,
		// whether signups are open, whether verification is required. Resolved
		// against the mail transport, because a code nobody can receive cannot
		// be a login requirement.
		authPolicy = config.LoadAuthPolicy(mailTransport != nil && mailTransport.Delivers)
		authService.WireDeployment(authPolicy, mailTransport != nil && mailTransport.Delivers)
		// Invitations answer to the same policy as the signup form.
		if organizationService != nil {
			organizationService.WireAuthPolicy(authPolicy)
		}
		// The database-backed settings: invitation expiry, the invite-link
		// switch, and whether an invitee may create their own account.
		if instanceSettings != nil {
			authService.WireInstanceSettings(instanceSettings)
			if organizationService != nil {
				organizationService.WireInstanceSettings(instanceSettings)
			}

			// Operator alerts. The channel list lives in the same settings
			// document, so this needs nothing else configured to work.
			opsNotifier = opsnotify.NewService(instanceSettings, emailNotificationService, config.AppBaseURL())
			authService.WireOperatorNotifier(opsNotifier)
			// Security alerts: admin sign-ins and admin access grants and revokes.
			tokenService.WireSessionObserver(opsnotify.NewAdminSignIns(opsNotifier, organizationRepoForHandler, adminRepository))
			if aware, ok := adminService.(interface {
				WireOperatorNotifier(admin.OperatorNotifier)
			}); ok && adminService != nil {
				aware.WireOperatorNotifier(opsNotifier)
			}
			if organizationService != nil {
				organizationService.WireOperatorNotifier(opsNotifier)
			}
			if aware, ok := warmupService.(interface {
				WireOperatorNotifier(warmupapp.OperatorNotifier)
			}); ok && warmupService != nil {
				aware.WireOperatorNotifier(opsNotifier)
			}
			if aware, ok := orgRiskService.(interface {
				WireOperatorNotifier(orgrisk.OperatorNotifier)
			}); ok && orgRiskService != nil {
				aware.WireOperatorNotifier(opsNotifier)
			}
			if aware, ok := stripeService.(interface {
				WireOperatorNotifier(stripe.OperatorNotifier)
			}); ok && stripeService != nil {
				aware.WireOperatorNotifier(opsNotifier)
			}
		}
		log.Printf("Auth policy: login_code=%s email_sign_in=%t show_codes=%t registration=%s (DISABLE_REGISTRATION) email_verification=%t sso_auto_provision=%t",
			authPolicy.LoginCode, authPolicy.EmailSignIn, authPolicy.ShowCodes, authPolicy.Registration, authPolicy.RequireEmailVerification, authPolicy.SSOAutoProvision)

		// Native-app social sign-in. Declared as the interface type so an
		// unconfigured provider stays a true nil (no typed-nil pitfall) and
		// the service reports it as unavailable.
		var appleIDTokens, googleIDTokens auth.IDTokenVerifier
		if authCfg.AppleIOSBundleID != "" {
			appleIDTokens = idtoken.AppleVerifier(authCfg.AppleIOSBundleID)
		}
		if authCfg.GoogleIOSClientID != "" {
			googleIDTokens = idtoken.GoogleVerifier(authCfg.GoogleIOSClientID)
		}
		authService.WireExternalIDTokens(appleIDTokens, googleIDTokens)

		var appleGrants *applegrant.Service
		// Federated identities keyed on (issuer, subject). Without this,
		// external sign-in resolves accounts by email alone, which is only safe
		// for issuers that control their own email namespace.
		identityRepository := repository.NewIdentityRepository(primaryDB.Pool)
		authService.WireIdentities(identityRepository)
		// A federated identity on a 2FA account links inside the 2FA verify.
		if twofaService != nil {
			twofaService.WireIdentityLinker(identityRepository)
		}
		// Apple refresh tokens, sealed and kept so a deleted account's sign-in is revoked at Apple.
		if credEncrypter != nil && authCfg.AppleKeySecret != "" {
			var nativeApple, webApple applegrant.Client
			if authCfg.AppleIOSBundleID != "" {
				if c, nerr := appleauth.New(authCfg.AppleIOSBundleID, authCfg.AppleTeamID, authCfg.AppleKeyID, authCfg.AppleKeySecret); nerr == nil {
					nativeApple = c
				}
			}
			if c, ok := appleAuthClient.(*appleauth.Client); ok && c != nil {
				webApple = c
			}
			if nativeApple != nil || webApple != nil {
				appleGrants = applegrant.New(repository.NewAppleSignInTokenRepository(primaryDB.Pool), credEncrypter,
					authCfg.AppleIOSBundleID, nativeApple, authCfg.AppleAppID, webApple)
				authService.WireAppleGrants(appleGrants)
			}
		}
		// Where a signup came from, written onto the new org once it exists.
		authService.WireAcquisition(organizationRepository)

		partnerStore := repository.NewPartnerReferralRepository(primaryDB.Pool)
		partnerProgram = partners.New(cfg.GetSecretOptional(ctx, "TOLT_API_KEY", "tolt/api_key", ""), partnerStore)
		signups := &partners.Signups{Tolt: partnerProgram, Store: partnerStore, DubKey: cfg.GetSecretOptional(ctx, "DUB_API_KEY", "dub/api_key", "")}
		if signups.DubKey != "" {
			go signups.DrainLegacy(ctx)
		}
		if partnerProgram != nil || signups.DubKey != "" {
			authService.WirePartners(signups)
		}
		if partnerProgram != nil {
			if w, ok := stripeService.(interface {
				WirePartners(stripe.PartnerAttribution)
			}); ok {
				w.WirePartners(partnerProgram)
			}
			if payers, ok := stripeService.(partners.PayerMatcher); ok {
				partnerProgram.WirePayerMatcher(payers)
			}
			if opsNotifier != nil {
				partnerProgram.WireOperatorNotifier(opsNotifier)
			}
			go partnerProgram.Start(ctx, time.Minute)
			log.Printf("Partner program: Tolt attribution on")
		}

		// Server-side product analytics. Nil (and therefore off) unless the
		// operator set POSTHOG_KEY, which no self-host does: the events are
		// only useful to whoever runs the hosted service. The client is
		// cookieless and never sends a user id, an org id or an email.
		postHogKey := cfg.LoadPostHogKey(ctx)
		productAnalytics := productanalytics.New(postHogKey, config.PostHogHost())
		authService.WireAnalytics(productAnalytics, analyticsHostFrom(os.Getenv("APP_URL")))
		stripeService.WireAnalytics(productAnalytics)
		// The /ingest reverse proxy follows the same switch, so an instance
		// that never configured PostHog does not relay to it either.
		postHogProxyEnabled = handler.PostHogProxyConfigured(postHogKey)

		// Generic OIDC. Discovery runs at boot: an unreachable issuer is a
		// configuration error worth surfacing now rather than as a login button
		// that always fails.
		if issuer := os.Getenv("OIDC_ISSUER_URL"); issuer != "" {
			oidcSvc, oerr := oidcauth.New(ctx, oidcauth.Config{
				IssuerURL:      issuer,
				ClientID:       os.Getenv("OIDC_CLIENT_ID"),
				ClientSecret:   os.Getenv("OIDC_CLIENT_SECRET"),
				RedirectURL:    oidcRedirectURL(),
				Scopes:         splitList(os.Getenv("OIDC_SCOPES")),
				AllowedDomains: splitList(os.Getenv("OIDC_ALLOWED_DOMAINS")),
				DefaultOrgID:   os.Getenv("OIDC_DEFAULT_ORG"),
				ProviderName:   os.Getenv("OIDC_PROVIDER_NAME"),
			})
			if oerr != nil {
				oidcDiscoveryErr = oerr.Error()
				log.Printf("Warning: OIDC disabled: %v", oerr)
			} else {
				oidcLogin = oidcSvc
				authService.WireFederatedProvider(models.IdentityProviderOIDC, oidcSvc)
				log.Printf("OIDC login enabled (issuer %s, redirect %s)", oidcSvc.Issuer(), oidcRedirectURL())
			}
		}

		// Sign in with Google in the browser. The redirect URI is logged
		// because it is the value that has to be registered at the provider.
		if authCfg.GoogleClientID != "" || authCfg.GoogleClientSecret != "" {
			redirect := ssoRedirectURL(authCfg.GoogleRedirectURI, "google")
			googleLogin, gerr := socialauth.NewGoogle(authCfg.GoogleClientID, authCfg.GoogleClientSecret, redirect)
			if gerr != nil {
				log.Printf("Warning: Sign in with Google disabled: %v", gerr)
			} else {
				authService.WireFederatedProvider(models.IdentityProviderGoogle, googleLogin)
				warnSSORedirectOrigin("Google", redirect)
				log.Printf("Sign in with Google enabled (redirect %s)", googleLogin.RedirectURL())
			}
		}

		// Sign in with Apple in the browser, on the same credentials the
		// native path uses. APPLE_APP_ID is the Services ID here.
		if appleAuthClient != nil {
			redirect := ssoRedirectURL(authCfg.AppleRedirectURI, "apple")
			appleLogin, aerr := socialauth.NewApple(appleAuthClient, authCfg.AppleAppID, redirect)
			if aerr != nil {
				log.Printf("Warning: Sign in with Apple disabled: %v", aerr)
			} else {
				authService.WireFederatedProvider(models.IdentityProviderApple, appleLogin)
				warnSSORedirectOrigin("Apple", redirect)
				log.Printf("Sign in with Apple enabled (redirect %s)", appleLogin.RedirectURL())
			}
		}
		externalAuthProviders = models.ExternalAuthProviders{
			AppleBundleID:     authCfg.AppleIOSBundleID,
			GoogleIOSClientID: authCfg.GoogleIOSClientID,
		}

		// Referrals already attributed are still rewarded and clawed back by the
		// Stripe webhooks, onto the referrer's customer balance.
		referralService := referral.NewService(
			repository.NewReferralRepository(primaryDB.Pool),
			planRepository,
			subscriptionRepository,
			userRepostory,
			auditService,
		)
		stripeService.WireReferral(referralService)
		referralService.WireBalancer(stripeService)
		var passkeyErr error
		passkeyService, passkeyErr = passkey.New(passkey.Deps{
			Repo:          webauthnRepository,
			UserRepo:      userRepostory,
			TokenService:  tokenService,
			Cache:         cache,
			RPID:          authCfg.WebAuthnRPID,
			RPDisplayName: authCfg.WebAuthnRPDisplayName,
			RPOrigins:     authCfg.WebAuthnRPOrigins,
		})
		if passkeyErr != nil {
			errs.CaptureFatal(passkeyErr)
			log.Fatal(passkeyErr)
		}
		passkeysUsable = passkeysUsableFor(os.Getenv("APP_URL"))
		authCache = cache
		warnDeploymentURLs(ctx, os.Getenv("APP_URL"))

		// First-owner bootstrap. A no-op once any user exists, so it runs on
		// every boot and only ever does something on a fresh install.
		bootstrapService = bootstrap.NewService(
			userRepostory,
			userService,
			organizationService,
			trialService,
			repository.NewAdminRepository(primaryDB.Pool),
			cache,
		)
		if berr := bootstrapService.Run(ctx); berr != nil {
			errs.CaptureException(berr)
			log.Printf("Warning: bootstrap failed: %v", berr)
		}

		emailMessageMapForHandler = repository.NewDurableEmailMessageMapRepository(primaryDB, cipherService)

		// Third-party integrations: OAuth connect flows + encrypted token
		// storage (sealed with the connecting user's DEK) + event-driven actions.
		integrationServiceForHandler = integration.NewService(integrationRepository, cipherService, integration.NewOAuthManager())
		// Fan platform events (replies, bounces, warmup health, booked meetings)
		// out to integration actions alongside customer webhooks.
		webhookService.WireDispatchSink(integrationServiceForHandler.DispatchAny)
		integrationServiceForHandler.SetEvents(webhookService)

		// Reflect the active infrastructure backends into storage_backends so
		// the admin UI can display what's running. Read-only entries — they
		// were chosen via env vars and changing them at runtime would orphan
		// existing ciphertext / DEKs.
		storageBackendRepo = repository.NewStorageBackendRepository(primaryDB)
		fleetNodeRepo = repository.NewFleetNodeRepository(primaryDB)
		fleetSettingsRepo = repository.NewFleetSettingsRepository(primaryDB)
		fleetNodeService = fleetnode.New(fleetNodeRepo, workerRepository, fleetSettingsRepo)
		nodeScopeService = nodescope.New(repository.NewNodeScopeRepository(primaryDB), cache.Client)
		// Idle unless a staged rollout was started; every replica may run it.
		go fleetNodeService.RunRolloutLoop(ctx, 30*time.Second)
		settingsRegistrar := settings.NewRegistrar(storageBackendRepo)
		bodyReader := settings.PrepareMessageBodies(ctx, primaryDB, s3.Name())
		settings.StartMessageBodies(ctx, primaryDB)
		if err := settingsRegistrar.RegisterAll(ctx, []settings.Backend{
			{Kind: "kms", Provider: kms.Name(), Display: kms.Name(), ReadOnly: true},
			{Kind: "encrypted_keys", Provider: encryptedKeys.Name(), Display: encryptedKeys.Name(), ReadOnly: true},
			{Kind: "blob", Provider: s3.Name(), Display: s3.Name(), Config: bodyReader, ReadOnly: true},
			{Kind: "eventbus", Provider: "kafka", Display: "kafka", ReadOnly: true},
		}); err != nil {
			errs.CaptureException(err)
			log.Printf("storage_backends registrar: %v", err)
		}

		// Autonomous fleet management background loops. Each runs on its own
		// interval and writes every action to decision_log. Cancel them via
		// the root context on shutdown.
		decisionLogRepo := repository.NewDecisionLogRepository(primaryDB)

		// Refresh worker_capacity_view every minute so placement, rotation,
		// scale all see fresh rolling metrics. The materialized
		// view is what aggregates the 1h windows across all workers.
		go jobrun.Loop(ctx, "worker_capacity_refresh", time.Minute, false, workerRepository.RefreshWorkerCapacityView)

		go (&fleet.Rotator{
			WorkerRepo: workerRepository,
			Assignment: workerAssignmentService,
			Decisions:  decisionLogRepo,
		}).Run(ctx)
		go (&fleet.Scaler{
			WorkerRepo: workerRepository,
			Decisions:  decisionLogRepo,
		}).Run(ctx)
		workerRepoForHandler = workerRepository

		// Releases service. Off by default for self-host (no vendor image
		// auto-roll, no GitHub polling on boot); set RELEASES_ENABLED=true to
		// point it at your own repo/registry.
		releasesService = releases.New(
			releases.Config{
				BackendVersion:  version.String(),
				Enabled:         getenvDefault("RELEASES_ENABLED", "false") == "true",
				GithubRepo:      getenvDefault("RELEASES_GITHUB_REPO", "warmbly/warmbly"),
				WorkerImageRepo: getenvDefault("RELEASES_WORKER_IMAGE_REPO", "ghcr.io/warmbly/warmbly/worker"),
				GithubToken:     os.Getenv("RELEASES_GITHUB_TOKEN"),
				SchemaGate:      eventschemas.Gate(codecImpl, version.Version),
			},
			fleetSettingsRepo,
		)
		releasesService.RunBootCheck(ctx)

		// Update indicator and one-click update. The release check is on by
		// default (one GitHub API read per interval); applying an update needs
		// the host-side updater (UPDATER_URL), which the compose stack ships as
		// the "updater" profile.
		updateInterval, _ := time.ParseDuration(getenvDefault("UPDATE_CHECK_INTERVAL", "30m"))
		updatesService = updates.New(updates.Config{
			Enabled:      getenvDefault("UPDATE_CHECK_ENABLED", "true") != "false",
			Interval:     updateInterval,
			Channel:      getenvDefault("UPDATE_CHANNEL", "stable"),
			GithubRepo:   getenvDefault("RELEASES_GITHUB_REPO", "warmbly/warmbly"),
			GithubToken:  os.Getenv("RELEASES_GITHUB_TOKEN"),
			UpdaterURL:   os.Getenv("UPDATER_URL"),
			UpdaterToken: getenvDefault("UPDATER_TOKEN", os.Getenv("INTERNAL_API_TOKEN")),
		})
		updatesService.Start(ctx)
		// The worker Auto Scaling Group scales on this; unset on every other deployment.
		if fleet := fleetmetrics.FleetName(); fleet != "" {
			go func() {
				if err := fleetmetrics.Run(ctx, primaryDB, fleet); err != nil {
					log.Printf("Warning: fleet utilization metric disabled: %v", err)
				}
			}()
		}

		messageBodies := repository.NewMessageBodyRepository(primaryDB, cipherService)
		eventsPublisher := events.NewPublisher(bus, s3, codecImpl, cipherService, messageBodies)

		// apiCfg.Hostname is the bind address, not a reachable base. Building
		// the mailbox-connect redirect_uri from it sends the provider
		// "0.0.0.0:8080/addresses/google/callback".
		oauth2Cfg := config.LoadOauth2(oauthPublicBaseURL(apiCfg.Hostname))
		// Recipient links use a separate purpose key when one is configured.
		unsubSigner = unsublink.NewWithReadKeys(authCfg.UnsubscribeSigningSecret, oauthPublicBaseURL(apiCfg.Hostname), authCfg.UnsubscribeReadSecrets, authCfg.UnsubscribeReadUntil)
		emailService = email.NewServiceWithWorker(
			emailRepostory,
			cipherService,
			featureGateService,
			warmupService,
			eventsPublisher,
			cache,
			&oauth2Cfg.InboxAuthorization,
			workerAssignmentService,
			streamingPublisher,
		)
		// Fan out email-account lifecycle events to customer webhooks.
		emailService.WireWebhooks(webhookService)
		// Every connect path checks the workspace's mailbox allowance
		// (fair use for paid plans, the free cap otherwise).
		emailService.WireMailboxAllowance(organizationService)
		emailService.WireMailboxCredentials(mailboxCredentials)
		emailService.WireCredentialDelivery(credentialDelivery)
		// A workspace's own Google and Microsoft apps carry its sign-ins; the Partnership plan uses no other.
		mailboxOAuthAppService = oauthapp.New(repository.NewMailboxOAuthAppRepository(primaryDB.Pool), cipherService, &oauth2Cfg.InboxAuthorization)
		emailService.WireOAuthApps(mailboxOAuthAppService, featureGateService)
		// Seed Graph delta cursors when the reconciler reloads mailboxes.
		emailService.WireGraphDelta(repository.NewEmailGraphDeltaRepository(primaryDB))
		// Provider push: Graph webhooks and Gmail watches wake the worker holding the mailbox.
		mailPushRepository := repository.NewMailboxPushRepository(primaryDB)
		mailPushSettings = mailpush.NewSettings(authCfg.AuthSecret, mailPushRepository)
		mailPushWaker = mailpush.NewWaker(mailPushRepository, eventsPublisher, cache)
		emailService.WirePush(mailPushSettings)
		// The Gmail equivalent: without it a reloaded mailbox re-bootstraps its
		// history cursor and skips everything that arrived since the last sync.
		emailService.WireEmailHistoryID(repository.NewEmailHistoryIDRepository(primaryDB))
		// Sync fair use: the policy a mailbox syncs under, its resumable
		// backfill state, and the saved IMAP folder cursors.
		emailSyncStateRepository = repository.NewEmailSyncStateRepository(primaryDB)
		emailService.WireSyncState(emailSyncStateRepository)
		emailService.WireMailboxes(repository.NewMailboxRepository(primaryDB))
		// A folder excluded from sync has its already-stored mail dropped at
		// the moment of the change, not a pass later.
		emailService.WireUnibox(repository.NewUniboxRepository(primaryDB))
		if instanceSettings != nil {
			emailService.WireSyncBudget(instanceSettings)
		}
		// A restricted organization's mailboxes join the free pool on connect.
		if aware, ok := emailService.(email.OrgRiskAware); ok {
			aware.WireOrgRisk(orgRiskRepository)
		}
		// The owner's hold shares the lifecycle the rebalancer moves.
		if aware, ok := emailService.(email.LifecycleAware); ok {
			aware.WireLifecycle(repository.NewSendLifecycleRepository(primaryDB))
		}
		if aware, ok := emailService.(email.CustomHostsAware); ok {
			aware.WireCustomHosts(customHosts)
		}
		analyticsRepository := repository.NewAnalyticsRepository(primaryDB)
		emailAccountErrorRepository := repository.NewEmailAccountErrorRepository(primaryDB)
		// A successful mailbox reconnect resolves the credential errors it fixed.
		emailService.WireAccountErrors(emailAccountErrorRepository)
		analyticsService = analytics.NewService(analyticsRepository, emailRepostory, campaignRepostory, emailAccountErrorRepository, warmupRepository)
		// A mailbox out of cold rotation says so in its drawer; an active one
		// needs no notice.
		if aware, ok := analyticsService.(analytics.LifecycleAware); ok {
			aware.WireLifecycle(repository.NewSendLifecycleRepository(primaryDB))
		}
		if aware, ok := analyticsService.(analytics.WarmupPlacementAware); ok {
			aware.WireWarmupPlacement(repository.NewWarmupPlacementRepository(primaryDB))
		}

		// Self-hosted warmup pool link, both roles. The cloud side hands out
		// codes and runs enrolled mailboxes as warmup-only accounts; the
		// self-hosted side keeps the link and mirrors the cloud's state.
		poolLinkRepository := repository.NewPoolLinkRepository(primaryDB.Pool, primaryDB.ConnectSession)
		poolLinkService = poollink.NewService(poolLinkRepository, emailRepostory, emailService, analyticsService, warmupRepository, featureGateService, organizationService)
		emailService.WirePoolLink(poolLinkRepository)
		if g, ok := featureGateService.(interface{ WirePoolLink(feature.PoolLinkReader) }); ok {
			g.WirePoolLink(poolLinkService)
		}
		if w, ok := poolLinkService.(poollink.CacheWirer); ok {
			w.WireCache(cache)
		}
		if w, ok := poolLinkService.(interface{ WireCampaigns(poollink.CampaignUsage) }); ok {
			w.WireCampaigns(campaignRepostory)
		}
		cloudLinkRepository := repository.NewCloudLinkRepository(primaryDB.Pool, credEncrypter, primaryDB.ConnectSession)
		emailService.WireCloudLink(cloudLinkRepository)
		cloudLinkService = cloudlink.NewService(cloudLinkRepository, emailRepostory, emailService)
		cloudLinkService.OnStandingChange(func(ctx context.Context, change models.CloudLinkStandingChange) {
			state, cloudUnknown, err := warmupRepository.GetKnownHealthState(ctx, change.EmailAccountID)
			// A missing Cloud report is no verdict; only a real hold beside it moves the band.
			if err == nil && (!cloudUnknown || state.Holds()) {
				err = workerRepository.SetEmailAccountRiskBand(ctx, change.EmailAccountID, models.RiskBandFromHealth(state))
			}
			if err != nil {
				log.Printf("cloud standing refresh: risk band update failed: %v", err)
			}
			warmupService.PublishHealthTransition(ctx, change.EmailAccountID, change.Previous, change.Current, change.Reason)
		})
		if reports, ok := analyticsService.(analytics.CloudWarmupReportsAware); ok {
			reports.WireCloudWarmupReports(cloudLinkService)
		}
		// Deleting a mailbox must also revoke its cloud-held credential.
		emailService.WireCloudUnenroll(cloudLinkService)
		emailService.WireCloudCredentials(cloudLinkService)
		// Warmup edits for Cloud-warmed mailboxes go to Warmbly Cloud, which owns them.
		emailService.WireCloudWarmup(cloudLinkService)
		cloudLinkService.OnSettingsChange(func(ctx context.Context, ids []uuid.UUID) {
			for _, id := range ids {
				acc, xerr := emailRepostory.GetByID(ctx, id)
				if xerr != nil || acc == nil {
					continue
				}
				orgID := ""
				if acc.OrganizationID != nil {
					orgID = acc.OrganizationID.String()
				}
				streamingPublisher.PublishAccountSynced(ctx, orgID, acc.UserID, acc.ID.String(), acc.Email, acc.Provider, acc.Status)
			}
		})

		rateLimitRepository := repository.NewRateLimitRepository(primaryDB)
		rateLimitService = ratelimit.NewService(cache, rateLimitRepository)
		sequenceService = sequence.NewService(sequenceRepostory)
		contactService = contact.NewService(contactRepostory, featureGateService, streamingPublisher)
		segmentRepository := repository.NewSegmentRepository(primaryDB)
		segmentService = segment.NewService(segmentRepository, contactRepostory)
		// Imports write segment include overrides, and every contact-mutating
		// path re-enrols the org's segment-linked campaigns.
		if aware, ok := contactService.(contact.SegmentAware); ok {
			aware.WireSegments(segmentRepository, segmentService)
		}
		// A new contact is an event: customer webhooks and "contact created"
		// automations hear about it from the one write path every creator uses.
		if aware, ok := contactService.(contact.WebhookAware); ok {
			aware.WireWebhooks(webhookServiceForHandler)
		}
		// Import previews place the columns no header matched; headers and
		// value kinds only, never a cell.
		if aware, ok := contactService.(contact.ColumnJudgeAware); ok && typeSafeClient != nil {
			aware.WireColumnJudge(typeSafeClient)
		}
		formRepository := repository.NewFormRepository(primaryDB)
		formEventRepository := repository.NewFormEventRepository(primaryDB)
		formService = form.NewService(formRepository)
		formService.SetContacts(contactService)
		formService.SetRealtime(streamingPublisher)
		formService.SetCaptcha(captcha)
		// Per-form triage of submissions; off per form until switched on.
		formService.SetTriage(typeSafeAsker(typeSafeClient))
		formService.SetWebhooks(webhookServiceForHandler)
		formService.SetContactReader(contactRepostory)
		formService.SetGeo(geoloc)
		formService.SetLinks(repository.NewFormLinkRepository(primaryDB))
		formService.SetEvents(formEventRepository)
		formService.SetDomains(organizationRepoForHandler)
		// One definition of the workspace's own domains, the only destinations a form or domain redirect may send a visitor to.
		ownDomains := owndomain.New(emailRepostory, organizationRepoForHandler)
		formService.SetOwnDomains(ownDomains)
		go jobs.NewFormEventsRetentionJob(formEventRepository).WireRetention(instanceSettings).Start(ctx, 12*time.Hour)
		formService.SetCustomHosts(customHosts)
		// White-label: a workspace's brand, else its agency's, else the deployment's.
		brandRepository := repository.NewBrandRepository(primaryDB.Pool)
		brandService = brandkit.NewService(brandRepository,
			brandkit.NewDBResolver(brandRepository, brandkit.PlanEntitlements{Subs: subscriptionRepository, Plans: planRepository}),
			planRepository, customHosts)
		// Verified agency portal domains serve the dashboard: CORS, OAuth returns and SSO trust exactly those.
		portals := brandkit.NewPortals(brandRepository)
		brandService.WirePortals(portals)
		config.SetPortalHosts(portals.Verified)
		tokenService.WirePortalResolver(portals.Binding)
		portalHandoffService = portalhandoff.NewService(portalhandoff.RedisStore{Cache: cache}, portals, tokenService, userRepostory)
		portalClients = middleware.NewPortalClientCache(repository.NewAgencyRepository(primaryDB.Pool))
		agencyMembers = repository.NewAgencyRepository(primaryDB.Pool)
		go jobs.NewFormsDomainSweep(organizationRepoForHandler, customHosts).WithPortals(brandRepository, brandService).Start(ctx, time.Hour)
		// Behind a Cloudflare for SaaS zone of their own, verified agency portal domains are registered there as they verify.
		portalEdge := edgehost.Open(repository.NewEdgeHostnameRepository(primaryDB.Pool, repository.EdgePortal),
			cfsaas.Config{ZoneID: config.CloudflareSaaSPortalZoneID(), APIToken: config.CloudflareSaaSPortalAPIToken(),
				Origin: config.CloudflareSaaSPortalOrigin(), Worker: config.CloudflareSaaSPortalWorker()},
			func() []string {
				return []string{config.PortalCNAMETarget(), config.FormsHostname(), config.TrackingHostname()}
			})
		if portalEdge.Enabled() {
			brandService.WireEdge(portalEdge)
			go portalEdge.Start(ctx)
		}
		go jobs.NewContactMailHostSweep(contactRepoForHandler, cache, streamingPublisher).Start(ctx)
		go jobs.NewContactLocationSweep(contactRepoForHandler, cache, streamingPublisher).Start(ctx)
		// A visibly bad import is filed on the workspace's posture. On its own
		// it can only reach `watch`, which changes nothing.
		if aware, ok := contactService.(contact.OrgRiskAware); ok && orgRiskService != nil {
			aware.WireOrgRisk(orgRiskService)
		}

		// On-demand Google Sheets -> leads sync (backend-only / control plane).
		// Reuses the integration service for the Google token + sheet reads and
		// the contact service for the upsert. No worker / scheduler involvement.
		leadSyncRepository := repository.NewLeadSyncRepository(primaryDB.Pool)
		leadSyncServiceForHandler = leadsync.NewService(leadSyncRepository, integrationServiceForHandler, contactService)

		apiKeyService = apikey.NewService(cache, apiKeyRepository)
		agencyKeyService = apikey.NewAgencyKeyService(repository.NewAgencyAPIKeyRepository(primaryDB.Pool), repository.NewAgencyRepository(primaryDB.Pool), cache)
		// A password change or reset can also end the user's app grants and the API keys they created.
		authService.WireCredentialRevokers(oauthService, apiKeyService, agencyKeyService)
		// `warmbly auth login`: the browser approval mints an ordinary API key
		// through the service above, so it has to be built after it.
		cliAuthService = cliauth.NewService(repository.NewCLIAuthRepository(primaryDB.Pool), apiKeyService, organizationService, userService, organizationRepository)
		crmService = crm.NewService(crmRepository)
		teamRepository := repository.NewTeamRepository(primaryDB.Pool)
		teamService = team.NewService(teamRepository)
		socketService = socket.NewService(cache, tokenService)

		// Task scheduler. Default (TASKS_PROVIDER=local): an in-process Postgres
		// poller, started below once the dispatch handler exists — no GCP, no
		// webhook, no emulator. TASKS_PROVIDER=gcloud keeps Google Cloud Tasks.
		var tasksClient tasksched.Scheduler
		var localTasks *tasksched.Local
		if config.TasksProvider() == "gcloud" {
			cloudTasksCfg, err := cfg.LoadCloudTasksConfig(ctx)
			if err != nil {
				errs.CaptureFatal(err)
				log.Fatal(err)
			}
			tasksWebhookURL = cloudTasksCfg.WebhookURL
			gclient, err := gtasks.NewClient(ctx, cloudTasksCfg.QueueName, cloudTasksCfg.WebhookURL, serviceAccount, cloudTasksCfg.EmulatorHost)
			if err != nil {
				errs.CaptureFatal(err)
				log.Fatal(err)
			}
			tasksClient = gclient
		} else {
			// Leave pool headroom for HTTP admission and result reconciliation.
			localTasks = tasksched.NewLocal(taskRepository, localTasksPollInterval(), 0,
				tasksched.WithPoolCapacity(int(primaryDB.Config().MaxConns)))
			tasksClient = localTasks
		}

		// Template & email send services
		templateService = template.NewService(templateRepository)

		// Sending behaviour. Wired onto the scheduler rather than passed to its
		// constructor so a deployment without it keeps every mailbox on the
		// legacy fixed cap and min-gap path.
		behaviorRepository := repository.NewBehaviorRepository(primaryDB.Pool)
		behaviorService = behaviorapp.NewService(behaviorRepository, emailRepostory)

		schedulerService := scheduler.NewSchedulerService(taskRepository, warmupRepository, campaignProgressRepository, emailRepostory, campaignRepostory, contactRepostory, campaignLogRepository)
		if aware, ok := schedulerService.(scheduler.BehaviorAware); ok {
			aware.WireBehavior(behaviorService)
		}
		// The mailbox drawer's warmup target reads the same sending plan the scheduler does.
		if aware, ok := analyticsService.(analytics.BehaviorAware); ok {
			aware.WireBehavior(behaviorService)
		}
		// The sending-domain authentication gate. Nil settings (no primary DB)
		// leaves the persisted auth state observe-only, which is the safe
		// direction: a missing policy must never block a send.
		if aware, ok := schedulerService.(scheduler.DomainAuthAware); ok && instanceSettings != nil {
			aware.WireDomainAuth(instanceSettings)
		}
		// Recipient-timezone send-time optimization reads the org's outreach
		// settings; without it every send stays on the sending mailbox's clock.
		if aware, ok := schedulerService.(scheduler.OutreachAware); ok {
			aware.WireOutreach(advancedRepository)
		}
		// A restricted organization sends less; a suspended one does not send.
		if aware, ok := schedulerService.(scheduler.OrgRiskAware); ok {
			aware.WireOrgRisk(orgRiskRepository)
		}
		// A resting mailbox keeps its warmup traffic but leaves cold rotation.
		if aware, ok := schedulerService.(scheduler.LifecycleAware); ok {
			aware.WireLifecycle(repository.NewSendLifecycleRepository(primaryDB))
		}
		// A mailbox no heartbeating worker holds is passed over, not picked:
		// the send path would refuse the hand-off with the same check.
		if aware, ok := schedulerService.(scheduler.WorkerLivenessAware); ok {
			aware.WireWorkerLiveness(tasks.NewWorkerLiveness(workerRepository, cache))
		}
		campaignService = campaign.NewService(campaignRepostory, taskRepository, emailRepostory, campaignLogRepository, featureGateService, dailyThrottleService, schedulerService, tasksClient, streamingPublisher)
		// The launch gate refuses a list that is known to be largely
		// undeliverable, using the same projection preflight reports.
		if aware, ok := campaignService.(campaign.AudienceAware); ok {
			aware.WireAudience(campaignAudienceRepository)
		}
		// A start checks the copy of every active A/B variant, not only the steps.
		if aware, ok := campaignService.(campaign.VariantAware); ok {
			aware.WireVariants(advancedRepository)
		}
		// A start with nothing left to send says whether verification is why.
		if aware, ok := campaignService.(campaign.ProgressAware); ok {
			aware.WireProgress(campaignProgressRepository)
		}
		// The send-plan read endpoint serves a background-computed snapshot
		// rather than walking the planner on the request, so a huge campaign's
		// plan read stays fast and bounded.
		if aware, ok := campaignService.(campaign.SnapshotAware); ok {
			aware.WireSnapshots(repository.NewCampaignSendPlanSnapshotRepository(primaryDB))
		}
		// The wizard's audience-versus-pool estimate counts segment members.
		if aware, ok := campaignService.(campaign.SegmentAware); ok {
			aware.WireSegments(segmentService)
		}
		// A start counts against the organization's own active-campaign limit, overrides included.
		if aware, ok := campaignService.(campaign.LimitsAware); ok {
			aware.WireLimits(organizationService)
		}
		if aware, ok := campaignService.(campaign.CustomHostsAware); ok {
			aware.WireCustomHosts(customHosts)
		}
		// Create and duplicate read the operator's daily new-campaign ceiling.
		var campaignCeiling dailythrottle.CampaignCeiling
		if instanceSettings != nil {
			campaignCeiling = instanceSettings
		}
		if aware, ok := campaignService.(campaign.CreationCeilingAware); ok {
			aware.WireCreationCeiling(campaignCeiling)
		}
		// Delete drops attachment objects and duplicate copies them, so the
		// campaign service needs the store the attachment handler writes to.
		if aware, ok := campaignService.(campaign.AttachmentAware); ok {
			aware.WireAttachments(attachmentRepoForHandler, s3ForHandler)
		}
		// Deleting a step cascades its attachment rows away, so the sequence
		// service needs the same store to drop the objects behind them.
		if aware, ok := sequenceService.(sequence.AttachmentAware); ok {
			aware.WireAttachments(attachmentRepoForHandler, s3ForHandler)
		}
		crossOrgCopyService = crossorgcopy.NewService(crossorgcopy.Deps{
			Orgs:        organizationService,
			Campaigns:   campaignRepostory,
			Templates:   templateRepository,
			Attachments: attachmentRepoForHandler,
			Images:      emailImageRepoForHandler,
			Storage:     s3ForHandler,
			Limits:      featureGateService,
			Throttle:    dailyThrottleService,
			Ceiling:     campaignCeiling,
			Logs:        campaignLogRepository,
		})
		// Attaching a lead to a running campaign has to wake that campaign's
		// parked send chain, or the lead sits queued until the chain's next
		// tick. Wired here because contactService is built before the scheduler
		// and Cloud Tasks client exist.
		if segmentService != nil {
			segmentService.SetCampaignWaker(campaignService)
			// Sweep enrolments are audited as campaign updates so teammates'
			// Leads tabs refresh through the audit spine.
			segmentService.SetEnrolmentAuditor(auditService)
		}
		// A form that feeds a campaign turns on its "Keep running for new
		// leads" setting, like a linked segment does.
		if formService != nil {
			formService.SetCampaigns(campaignService)
		}
		if contactService != nil {
			contactService.SetCampaignWaker(campaignService)
			// The contact drawer's "next action" is a read-only pass through
			// the scheduler's own constraints, never a stored time.
			if previewer, ok := schedulerService.(scheduler.ContactSendPreviewer); ok {
				contactService.SetNextSendPreviewer(previewer)
			}
		}
		emailSendService = emailsend.NewService(taskRepository, emailRepostory, userRepostory, schedulerService, tasksClient, featureGateService, dailyThrottleService)
		if aware, ok := emailSendService.(emailsend.OrgRiskAware); ok {
			aware.WireOrgRisk(orgRiskRepository)
		}
		if aware, ok := emailSendService.(emailsend.TrackedLinksAware); ok {
			aware.WireTrackedLinks(trackedLinkRepository)
		}
		if aware, ok := emailSendService.(emailsend.SuppressionAware); ok {
			aware.WireSuppression(advancedRepository)
		}
		composeService = compose.NewService(emailRepostory, repository.NewComposeRepository(primaryDB))
		// uniboxService is constructed here (rather than alongside the
		// other service constructors above) because cancel-scheduled
		// needs the Cloud Tasks client for best-effort DeleteTask, and
		// tasksClient isn't initialised until the Cloud Tasks config
		// block runs.
		uniboxService = unibox.NewService(cache, s3, uniboxRepository, taskRepository, tasksClient, messageBodies)
		// Read and unread in the unibox are carried out to the mailbox itself,
		// so a thread read here is read in Gmail too.
		uniboxService.WireProviderRelay(eventsPublisher)
		// The agency home and cross-client inbox read each client through the caller's membership in it.
		if agencyService != nil {
			agencyHomeService = agencyhome.NewService(agencyService, repository.NewAgencyHomeRepository(primaryDB.Pool), organizationService, uniboxService, featureGateService)
		}

		// Org AI skills (playbooks): CRUD for settings + prompt injection + the
		// load_skill tool source.
		skillsService = skills.NewService(repository.NewSkillRepository(primaryDB))

		// The advanced-outreach brain also answers "is this recipient
		// suppressed?", which the compose/reply send tools consult before
		// sending. Constructed here (ahead of its event wiring below) so the AI
		// tool registry can hold the suppression checker.
		advancedService = advanced.NewService(
			advancedRepository,
			campaignRepostory,
			emailRepostory,
			taskRepository,
			contactRepostory,
			campaignProgressRepository,
			crmRepository,
			categoryRepostory,
			uniboxRepository,
			tasksClient,
			warmupService,
		)
		// Preflight reports the same projection the launch gate acts on, so
		// the dialog cannot say one thing and the launch another.
		if aware, ok := advancedService.(advanced.AudienceAware); ok {
			aware.WireAudience(campaignAudienceRepository)
		}
		// Preflight's content check weighs attachments the way the send path
		// does, so the launch dialog and the campaign feed agree on the score.
		if aware, ok := advancedService.(advanced.AttachmentAware); ok {
			aware.WireAttachments(attachmentRepoForHandler)
		}

		// Migrations from other outreach tools; the mailbox importer is wired once it exists.
		toolMigrationDeps := toolmigrate.Deps{
			Repo:       repository.NewToolMigrationRepository(primaryDB),
			Registry:   toolmigrate.Registry(),
			Sealer:     credEncrypter,
			Contacts:   contactService,
			Campaigns:  campaignService,
			Steps:      sequenceService,
			Outreach:   advancedService,
			Categories: contactRepostory,
			Members:    organizationService,
			Auditor:    auditService,
		}
		if agencyService != nil {
			toolMigrationDeps.Agencies = agencyService
			toolMigrationDeps.AgencyClients = repository.NewAgencyHomeRepository(primaryDB.Pool)
		}
		toolMigrationService = toolmigrate.NewService(toolMigrationDeps)
		toolMigrations = toolMigrationService

		// Shared AI tool registry: every tool calls a service-layer function as
		// the invoking user, so the dashboard agent (M3) and MCP server (M8) can
		// never exceed the caller's permissions. Built once here with the same
		// service instances the HTTP handlers use.
		aiToolRegistry = aitools.BuildRegistry(aitools.Deps{
			Autonomy:    repository.NewAgentAutonomyRepository(primaryDB),
			MailboxLock: &aiMailboxLock,
			AdvisorRefresh: func(orgID uuid.UUID) {
				if advisorService != nil {
					advisor.RefreshNow(advisorService, orgID, "change")
				}
			},
			Contacts:    contactService,
			CRM:         crmService,
			Campaigns:   campaignService,
			Analytics:   analyticsService,
			Unibox:      uniboxService,
			Automations: integrationServiceForHandler,
			Audit:       auditService,
			Search:      aiSearch,
			Reader:      webReader,
			WorkspaceSearch: func(ctx context.Context, orgID uuid.UUID) generation.SearchClient {
				if leadFinderServiceForHandler == nil {
					return nil
				}
				return leadFinderServiceForHandler.WorkspaceWebSearch(ctx, orgID)
			},
			Cache:          cache,
			Emails:         emailService,
			EmailSend:      emailSendService,
			Compose:        composeService,
			Warmup:         warmupService,
			Sequences:      sequenceService,
			Org:            organizationService,
			APIKeys:        apiKeyService,
			Webhooks:       webhookServiceForHandler,
			Subscription:   subscriptionService,
			Segments:       segmentService,
			Forms:          formService,
			Advanced:       advancedService,
			Suppressions:   advancedService,
			FeatureGate:    featureGateService,
			ToolMigrations: toolMigrations,
			Skills:         skillsService,
			ReplyDrafts:    repository.NewAIDraftRepository(primaryDB.Pool),
			DraftReady:     streamingPublisher.PublishAIDraftReady,
			AppBaseURL:     cfg.GetStringOptional(ctx, "APP_BASE_URL", "app_base_url", ""),
			// tasksService is built later in boot, so it is read at call time.
			WarmupScheduler: func(ctx context.Context, accountID uuid.UUID) error {
				if tasksService == nil {
					return nil
				}
				return tasksService.EnsureWarmupScheduled(ctx, accountID)
			},
		})

		// Connected MCP servers (client direction): their enabled tools are
		// contributed to the dashboard agent per-org (approval-gated, never
		// auto-allowed).
		mcpService = mcp.NewService(repository.NewMCPRepository(primaryDB), cipherService)
		aiToolRegistry.AddDynamicSource(mcpService)

		// Dashboard AI agent: sessions + streamed, approval-gated, credit-charged
		// runs over the tool registry. Only constructed when a provider is set.
		if aiProvider != nil {
			aiAgentService = aiagent.NewService(
				repository.NewAgentRepository(primaryDB),
				aiToolRegistry, aiProvider, creditService, featureGateService, auditService, skillsService,
				aiagent.NewVoicePreamble(organizationService),
				organizationService,
			)
			// Contact research agent + its bounded background drain pool.
			researchService = research.NewService(
				repository.NewResearchRepository(primaryDB),
				aiToolRegistry, aiProvider, creditService, featureGateService,
				contactService, organizationService, streamingPublisher, skillsService,
			)
			researchService.StartDrainPool(ctx)
		}
		// Fan reply + bounce events from the advanced-outreach brain out to
		// customer webhooks AND third-party integration actions (Slack / CRM).
		advancedService.WireDispatcher(webhookService)
		// Let instant action chains (reply/open/click branches) launch a
		// "run_automation" node, the same flow the scheduler runs at a step
		// boundary. Backend ingests deliverability + can process replies too.
		advancedService.WireAutomationRunner(integrationServiceForHandler)
		// Wire native (Warmbly-internal) automation actions + realtime now that
		// the advanced/contact/org services exist (the integration service was
		// constructed earlier).
		integrationServiceForHandler.SetNativeActions(nativeactions.Adapter{
			Adv:        advancedService,
			Contacts:   contactRepostory,
			Orgs:       organizationRepository,
			ContactSvc: contactService,
			Campaigns:  campaignService,
		})
		integrationServiceForHandler.SetPublisher(streamingPublisher)
		// AI automation nodes (ai_step / ai_switch) run over the same provider +
		// credit ledger as the rest of the AI layer. Nil provider (no AI_PROVIDER)
		// leaves the nodes returning a clean "not available".
		integrationServiceForHandler.SetAI(aiProvider, creditService, organizationRepository)
		// The AI switch's optional web search shares the same pluggable backend as
		// the campaign switch and dashboard agent.
		integrationServiceForHandler.SetAISearch(aiSearch)

		// Native Salesforce sync: events are recorded ahead of the webhook
		// throttle, and the loops log them as Tasks, pull changes back and run
		// recurring list-view imports.
		salesforceServiceForHandler = salesforce.NewService(salesforce.Deps{
			Repo:         repository.NewSalesforceRepository(primaryDB.Pool),
			Integrations: integrationServiceForHandler,
			Cipher:       cipherService,
			Contacts:     contactService,
			Holds:        campaignProgressRepository,
			Suppression:  advancedRepository,
			Subscription: contactRepostory,
		})
		integrationServiceForHandler.SetSalesforce(salesforceServiceForHandler)
		webhookService.WireRecordSink(salesforceServiceForHandler.Recorder().Record)
		go jobrun.Loop(ctx, "salesforce_activity_drain", 30*time.Second, true, salesforceServiceForHandler.Drain)
		go jobrun.Loop(ctx, "salesforce_pull", 5*time.Minute, false, salesforceServiceForHandler.Pull)
		go jobrun.Loop(ctx, "salesforce_recurring_imports", 5*time.Minute, false, salesforceServiceForHandler.RunRecurring)
		go jobrun.Loop(ctx, "salesforce_activity_prune", 24*time.Hour, false, salesforceServiceForHandler.Prune)

		// Apollo list imports and enrichment, and Clay's inbound rows; both run
		// through the contact importer.
		companyEnrichServiceForHandler = companyenrich.NewService(companyenrich.Deps{
			Integrations: integrationServiceForHandler,
			Contacts:     repository.NewCompanyEnrichContactRepository(primaryDB, contactRepostory),
			Importer:     contactService,
		})
		integrationServiceForHandler.SetCredentialCheck(models.IntegrationCompanyEnrich, companyEnrichServiceForHandler.CredentialCheck)

		apolloServiceForHandler = apollo.NewService(apollo.Deps{
			Repo:         repository.NewApolloRepository(primaryDB.Pool),
			Integrations: integrationServiceForHandler,
			Contacts:     contactService,
		})
		go jobrun.Loop(ctx, "apollo_recurring_imports", 5*time.Minute, false, apolloServiceForHandler.RunRecurring)
		go jobrun.Loop(ctx, "apollo_enrichment_runs", time.Minute, true, apolloServiceForHandler.RunPendingEnrichment)
		clayServiceForHandler = clay.NewService(clay.Deps{
			Repo:         repository.NewClayRepository(primaryDB.Pool),
			Integrations: integrationServiceForHandler,
			Contacts:     contactService,
		})
		// Port reply-classifier Layer 3 onto the platform provider (OpenAI-first,
		// self-hostable). Platform-paid, never charged to org credits. Nil provider
		// leaves Layer 3 disabled (the ambiguous middle resolves to "unknown").
		if aiProvider != nil {
			replyclassify.SetModelClassifier(func(ctx context.Context, system, user string) (string, error) {
				res, err := aiProvider.Complete(ctx, generation.CompletionRequest{System: system, Prompt: user, MaxTokens: replyclassify.ModelMaxTokens, Temperature: generation.Deterministic()})
				if err != nil {
					return "", err
				}
				return res.Text, nil
			})
		}
		if typeSafeClient != nil {
			// The typed layer is asked before the LLM one, and answers from the
			// tagger's stored verdict when the message has one.
			replyclassify.SetTypedClassifier(inboxtag.ReplyClassifier(typeSafeClient, inboxTagRepository))
		}
		// In-app notifications: API reads/writes happen here; also wire the gate
		// onto the backend's advanced service (deliverability webhooks can ingest
		// here too).
		notificationService = notification.NewService(repository.NewNotificationRepository(primaryDB.Pool), streamingPublisher)
		// Saved list layouts: each member's columns and sort per dashboard list.
		viewPreferencesService = viewprefs.NewService(repository.NewViewPreferencesRepository(primaryDB.Pool))
		// Mobile push (APNs): device registration always works; delivery only
		// activates when the APNS_* env is configured. The Redis client backs
		// the shared immediate-then-digest push window. The sender stays a nil
		// interface (not a typed-nil *apns.Client) when unconfigured.
		var pushSender notification.PushSender
		if apnsClient, aerr := apns.FromEnv(); aerr != nil {
			log.Printf("Warning: APNs push disabled: %v", aerr)
		} else if apnsClient != nil {
			pushSender = apnsClient
		}
		notificationService.WirePush(pushSender, repository.NewDeviceTokenRepository(primaryDB.Pool), cache.Client)
		advancedService.WireNotifier(notificationService)
		agencyService.WireNotifier(notificationService)
		if balanceService != nil {
			balanceService.WireNotifier(notificationService)
		}
		// New-device sign-in alerts: the token service fires this on session
		// creation from an unrecognized device, delivered as a security
		// notification (in-app + email per the user's channels).
		tokenService.WireSignInAlerter(notification.NewSignInAlerter(notificationService))
		advancedService.WireRealtime(streamingPublisher)
		// Inbox agent (M10): the draft repo the review endpoints read, plus the
		// agent wired onto the advanced service so any reply processed here also
		// drafts. Paid + opt-in checked inside; nil provider leaves it inert.
		aiDraftRepo = repository.NewAIDraftRepository(primaryDB.Pool)
		inboxAgentService := inboxagent.NewService(
			aiProvider, creditService, featureGateService,
			organizationRepository, uniboxRepository, skillsService,
			contactRepostory, aiDraftRepo, streamingPublisher,
		)
		inboxAgentService.WireDraftGate(inboxtag.NewDraftGate(inboxTagRepository))
		inboxAgentService.WireAutomaticReplies(inboxTagRepository, repository.NewAgentAutonomyRepository(primaryDB))
		advancedService.WireInboxAgent(inboxAgentService)
		// A reply queued on a thread resolves its pending agent draft, whichever path sent it.
		if aware, ok := emailSendService.(emailsend.ThreadDraftsAware); ok {
			aware.WireThreadDrafts(&inboxagent.DraftSettler{Drafts: aiDraftRepo, Audit: auditService})
		}
		// Slack app: the assistant, the inbox mirror's actions and notifications.
		// Built here because it needs the agent, the tool registry and the drafts.
		var slackRedis *redis.Client
		if authCache != nil {
			slackRedis = authCache.Client
		}
		slackService = slackapp.New(slackapp.Deps{
			Integrations: integrationServiceForHandler, Repo: repository.NewSlackRepository(primaryDB),
			Orgs: organizationService, Agent: aiAgentService, Registry: aiToolRegistry,
			Audit: auditService, Redis: slackRedis,
			Threads: uniboxRepository, Labels: repository.NewTagCategoryStore(primaryDB.Pool),
			Drafts: aiDraftRepo, Users: userRepostory, Bans: userRepostory, Tasks: taskRepository, Campaigns: campaignRepostory,
			Cipher: cipherService,
		})
		notificationService.WireDelivery(emailNotificationService, slackService, userRepostory, organizationRepoForHandler)
		if aware, ok := emailSendService.(emailsend.ReplyObserverAware); ok {
			aware.WireReplyObserver(slackService)
		}
		organizationService.WireMemberRemoval(slackService.OnMemberRemoved)
		integrationServiceForHandler.SetSlackInstallHook(slackService)
		aitools.RegisterSlackTools(aiToolRegistry, slackService, auditService)
		slackService.StartMaintenance(ctx)
		// The classified intent lands on the contact's progress for the
		// reply_intent branch condition.
		advancedService.WireInboxTags(inboxTagRepository)
		if typeSafeClient != nil {
			// A bounce whose reason does not name the recipient is classified, so a
			// reputation or policy block does not suppress a good address.
			advancedService.WireBounceJudge(typeSafeClient)
		}
		emailSender := tasks.NewEmailSender(emailRepostory, eventsPublisher)
		if aware, ok := emailSender.(interface {
			WireSendAdmission(repository.OutboundAdmissionRepository)
		}); ok {
			aware.WireSendAdmission(taskRepository.(repository.OutboundAdmissionRepository))
		}
		// Never hand a send to a worker that stopped heartbeating: nothing
		// would execute it and nothing would report it, so the step would
		// look sent forever. The worker reconciler re-places the mailbox; a
		// campaign retries on its next pass, and a unibox send is refused and
		// reported to the mailbox owner.
		if liveness, ok := emailSender.(interface{ WireWorkerLiveness(tasks.WorkerLiveness) }); ok {
			liveness.WireWorkerLiveness(tasks.NewWorkerLiveness(workerRepository, cache))
		}
		tasksService = tasks.NewService(
			tasksClient,
			generationClient,
			streamingPublisher,
			eventsPublisher,
			schedulerService,
			cipherService,
			emailSender,
			featureGateService,
			warmupService,
			taskRepository,
			warmupRepository,
			warmupRoutingRepository,
			warmupContentRepo,
			campaignProgressRepository,
			emailRepostory,
			campaignRepostory,
			contactRepostory,
			campaignLogRepository,
			advancedService,
			attachmentRepoForHandler,
			trackedLinkRepository,
			integrationServiceForHandler, // AutomationRunner for campaign run_automation steps
		)
		tasksService.SetUnsubscribeLinks(unsubSigner, unsubscribeLinkRepository)
		mailboxConnectService = mailboxconnect.New(repository.NewMailboxConnectLinkRepository(primaryDB.Pool), emailService, tasksService,
			organizationService, connectDescriber{orgs: organizationService, apps: mailboxOAuthAppService}, cache, oauthPublicBaseURL(apiCfg.Hostname))
		// Sequence action nodes that pin a contact into or out of a segment,
		// both on the scheduled path (tasks) and the instant reply path (advanced).
		if aware, ok := tasksService.(tasks.SegmentAware); ok {
			aware.WireSegments(segmentRepository)
		}
		if aware, ok := advancedService.(advanced.SegmentAware); ok {
			aware.WireSegments(segmentRepository)
		}
		// A restricted organization warms in the free pool, whatever it pays.
		if aware, ok := tasksService.(tasks.OrgRiskAware); ok {
			aware.WireOrgRisk(orgRiskRepository)
		}
		// Campaign "ai" sequence steps run over the same provider + credit
		// ledger as the automation AI nodes. Nil provider leaves them
		// returning a clean "not available".
		tasksService.SetAI(aiProvider, creditService, organizationRepository)

		// The Review tab, and the per-lead copies the send path reads.
		campaignReviewRepository := repository.NewCampaignReviewRepository(primaryDB.Pool)
		if aware, ok := tasksService.(tasks.LeadReviewAware); ok {
			aware.WireLeadReview(campaignReviewRepository)
		}
		if emails, ok := tasksService.(tasks.LeadEmailsService); ok {
			leadReviewService = &leadreview.Service{
				Campaigns:     campaignService,
				Contacts:      leadreview.RepoContacts{Repo: contactRepoForHandler},
				Repo:          campaignReviewRepository,
				Emails:        emails,
				Steps:         tasksService,
				Undeliverable: campaignProgressRepository,
			}
		}

		// Client connect links: a client connects mailboxes into a workspace through the same connect paths.
		connectLinkService = connectlink.New(connectlink.Deps{
			Repo:       repository.NewClientConnectLinkRepository(primaryDB),
			Mailboxes:  emailService,
			Workspaces: organizationService,
			Warmup:     tasksService,
			Notifier:   notificationService,
			Captcha:    captcha,
			Redis:      cache.Client,
			Brands:     brandService.Resolver(),
			BaseURL:    brandService.PortalBaseURL,
		})

		// Client reports: shared by link on the public page host and emailed on a schedule.
		clientReportService = clientreport.New(clientreport.Deps{
			Repo:      repository.NewClientReportRepository(primaryDB.Pool),
			Analytics: analyticsService,
			Brands:    brandService.Resolver(),
			Hosts:     brandService,
			Mail:      emailNotificationService,
			LinkKey:   clientreport.EmailLinkKey(authCfg.AuthSecret),
		})
		go clientReportService.Start(ctx, time.Minute)

		// Mailbox imports: files and pasted lists connected in the background,
		// with each domain's mail host detected from its DNS.
		// One prover for every DNS ownership proof, keyed by the instance secret.
		domainProver := domainproof.New(authCfg.DomainProofSecret)

		// Whole-domain connects: Google Workspace delegation to the instance's
		// service account, Microsoft 365 consent to its Outlook app.
		outlookApp := oauth2Cfg.InboxAuthorization.Outlook
		// A Workspace admin proves the domain by signing in with Google, through
		// the dashboard's own sign-in client (openid and email only) and its
		// callback; the mailbox client stands in only where sign-in is off.
		var googleSignin *oauth2.Config
		if redirect := ssoRedirectURL(authCfg.GoogleRedirectURI, "google"); authCfg.GoogleClientID != "" && authCfg.GoogleClientSecret != "" && redirect != "" {
			googleSignin = &oauth2.Config{
				ClientID: authCfg.GoogleClientID, ClientSecret: authCfg.GoogleClientSecret, RedirectURL: redirect,
				Scopes: []string{"openid", "email"}, Endpoint: google.Endpoint,
			}
		} else if g := oauth2Cfg.InboxAuthorization.Google; g != nil && g.ClientID != "" && g.ClientSecret != "" {
			googleSignin = &oauth2.Config{
				ClientID: g.ClientID, ClientSecret: g.ClientSecret, RedirectURL: g.RedirectURL,
				Scopes: []string{"openid", "email"}, Endpoint: g.Endpoint,
			}
		}
		var googleMailboxClientID string
		// Named only when the client can complete a sign-in, so the dashboard offers no Google reconnect that cannot work.
		if g := oauth2Cfg.InboxAuthorization.Google; g != nil && g.ClientSecret != "" {
			googleMailboxClientID = g.ClientID
		}
		delegationService = delegation.NewService(delegation.Deps{
			Repo:              repository.NewDomainGrantRepository(primaryDB),
			Mailboxes:         emailService,
			Store:             emailRepostory,
			Cache:             cache,
			GoogleKey:         config.GoogleDelegationKey(),
			GoogleGrantKey:    config.GoogleGrantKey(),
			MicrosoftClientID: outlookApp.ClientID,
			MicrosoftSecret:   outlookApp.ClientSecret,
			MicrosoftRedirect: outlookApp.RedirectURL,
			GoogleSignin:      googleSignin,
			Prover:            domainProver,

			GoogleMailboxClientID: googleMailboxClientID,
		})
		if w, ok := poolLinkService.(interface {
			WireDelegation(poollink.DelegatedTokenBroker)
		}); ok {
			w.WireDelegation(delegationService)
		}
		go delegationService.StartHealth(ctx)

		// The store: domains and mailboxes bought through GraphKit. GRAPHKIT_* wins; otherwise the API key saved in the admin panel turns it on.
		storeCfg := config.LoadGraphKit()
		if err := storeCfg.Validate(); err != nil {
			errs.CaptureFatal(err)
			log.Fatal("Store: ", err)
		}
		storeDeps := store.Deps{
			Repo: repository.NewStoreRepository(primaryDB), Credits: creditService, Retail: instanceSettings,
			Billing:   store.StripeBilling{Subs: subscriptionRepository, Customers: stripeService},
			People:    store.Directory{Users: userRepostory, Orgs: organizationRepository},
			Delegator: delegationService, Mailboxes: emailService, Publisher: streamingPublisher,
			// Buying needs a paid plan; the gate answers yes on a self-host.
			Plans: featureGateService, Ops: opsNotifier,
			// A mailbox is priced by the plan the workspace pays at.
			Subscriptions: subscriptionRepository,
			// Mailbox photos are private objects; a new domain forwards to the workspace's brand website by default.
			Blobs: s3ForHandler, Websites: brandRepository,
			// Only a self-host shows an unconfigured store as locked; hosted keeps it hidden until the key is added.
			SelfHosted: config.SelfHosted(),
		}
		if balanceService != nil {
			storeDeps.Cards = balanceService
			storeDeps.ConnectSession = primaryDB.ConnectSession
		}
		if notificationService != nil {
			storeDeps.Notifier = notificationService
		}
		storeService = store.New(storeDeps)
		storeService.WireConnectionSettings(repository.NewStoreConnectionRepository(primaryDB.Pool, credEncrypter), storeCfg)
		if connectLinkService != nil {
			// Purchased Google mailboxes connect by the mail vendor's sign-in through single-mailbox connect links.
			storeService.WireSignIns(connectLinkService, repository.NewStoreSignInLinkRepository(primaryDB.Pool))
			connectLinkService.WirePartnerLinks(storeService.SignInLinks())
		}
		graphKitWorkspaceService = &graphkitworkspace.Service{Publisher: streamingPublisher, Repo: repository.GraphKitWorkspaces{Pool: primaryDB.Pool}, Cipher: cipherService, Cache: cache}
		if oauthService != nil {
			oauthService.WireGraphKitRevocation(graphKitWorkspaceService.Revoke)
		}
		socialServiceForHandler = social.New(social.Deps{
			Workspace: graphKitWorkspaceService,
			Store:     storeService, Repo: repository.NewSocialRepository(primaryDB), Credits: creditService,
			Publisher: streamingPublisher, Contacts: contactService, Cipher: cipherService,
			Replies: advancedService, Campaigns: campaignService, CampaignLogs: campaignLogRepository,
		})
		storeService.WireSocial(socialServiceForHandler)
		if aware, ok := campaignService.(campaign.SocialDemandAware); ok {
			aware.WireSocialDemand(socialServiceForHandler.RefreshDemand)
		}
		aitools.RegisterGraphKitWorkspaceTools(aiToolRegistry, graphKitWorkspaceService)
		// Social steps in campaigns: queued by the task handler, scheduled without a mailbox when a campaign has none.
		if aware, ok := tasksService.(tasks.SocialAware); ok {
			aware.WireSocial(socialServiceForHandler)
		}
		if aware, ok := schedulerService.(scheduler.SocialAware); ok {
			aware.WireSocial(repository.NewSocialRepository(primaryDB))
		}
		delegationService.WirePurchasedTokens(storeService)
		delegationService.WireConsentWaker(storeService.WakeMicrosoftConsent)
		// A card saved after a refused store charge pays what is unpaid at once.
		if cs, ok := stripeService.(interface {
			WireCardSaved(func(context.Context, uuid.UUID))
		}); ok {
			cs.WireCardSaved(func(ctx context.Context, orgID uuid.UUID) {
				if err := storeService.RetryUnpaid(ctx, orgID); err != nil {
					log.Printf("Store: retrying unpaid charges after a card update failed: %v", err)
				}
			})
		}
		storeService.Start(ctx)
		if storeCfg.Enabled() {
			if err := storeService.Connect(storeCfg, store.SourceEnvironment); err != nil {
				errs.CaptureFatal(err)
				log.Fatal("Store: ", err)
			}
			if storeCfg.Fake() {
				log.Printf("Store: using the in-process GraphKit simulator")
			}
		} else if err := storeService.LoadConnection(ctx); err != nil {
			log.Printf("Store: reading the GraphKit connection saved in the admin panel failed: %v", err)
		}
		go storeService.WatchConnection(ctx)
		aitools.RegisterStoreTools(aiToolRegistry, storeService, auditService)
		if storeService.Enabled() {
			log.Printf("Store: on (%s, from the %s)", storeService.Mode(), storeService.Source())
		} else if live, err := storeService.PurchasesWithoutConnection(ctx, nil); err == nil && live != nil {
			log.Printf("WARNING Store: GraphKit is not configured, but %d purchased mailboxes and %d domains bought here are still live. "+
				"Their renewals, monthly billing and Google mailbox connections are paused until GraphKit is configured: set GRAPHKIT_API_KEY "+
				"or add the API key under Setup and health > Integrations in the admin panel.", live.Mailboxes, live.Domains)
		}

		// Inbox vendor accounts: keys sealed per workspace, mailboxes imported by API.
		var sandboxVendors func(string, map[string]string) (mailvendor.Client, error)
		if u := config.MailvendorSandboxURL(); u != "" {
			log.Printf("inbox vendors: using the sandbox mock at %s", u)
			sandboxVendors = func(vendor string, fields map[string]string) (mailvendor.Client, error) {
				return mailvendor.New(vendor, fields, mailvendor.WithBaseURL(u+"/"+vendor))
			}
		}
		vendorConnService = vendorconn.NewService(vendorconn.Deps{
			Repo:      repository.NewVendorConnectionRepository(primaryDB),
			Cipher:    cipherService,
			Mailboxes: emailRepostory,
			Reconnect: emailService,
			Grants:    delegationService,
			Consent:   emailService,
			Cache:     cache,
			NewClient: sandboxVendors,
		})
		vendorConnService.WireGraphKit(storeService)
		vendorConnService.Workspace = graphKitWorkspaceService
		storeService.WireLinkedMailboxes(vendorConnService)
		delegationService.WireLinkedTokens(vendorConnService)
		// A client names its own vendor account on a connect link.
		if connectLinkService != nil {
			connectLinkService.WireVendors(vendorConnService)
		}
		// An agency holds a vendor account once and uses it in any client workspace.
		if agencyService != nil {
			vendorConnService.WireAgencies(repository.NewAgencyVendorRepository(primaryDB), agencyService, repository.NewAgencyHomeRepository(primaryDB.Pool), credEncrypter)
		}

		// Sending domains: tracking host per domain and the bare-domain redirect.
		sendingDomainService = sendingdomain.NewService(repository.NewDomainRedirectRepository(primaryDB), emailRepostory, nil, domainProver)
		sendingDomainService.WireAuditor(auditService)
		// A website the workspace proves with its TXT record becomes one of its own domains too.
		ownDomains.WireWebsites(repository.NewWebsiteDomainRepository(primaryDB), domainProver, nil)
		sendingDomainService.WireOwnDomains(ownDomains)
		sendingDomainService.WireCustomHosts(customHosts)
		// Behind a Cloudflare for SaaS zone, every served customer name is registered there as it verifies.
		if edge := cfsaas.New(cfsaas.Config{ZoneID: config.CloudflareSaaSZoneID(), APIToken: config.CloudflareSaaSAPIToken(), Origin: config.CloudflareSaaSOrigin()}); edge != nil {
			edgeHosts := edgehost.New(repository.NewEdgeHostnameRepository(primaryDB.Pool, repository.EdgeTracking), edge, func() []string {
				return []string{config.TrackingHostname(), config.FormsHostname()}
			})
			sendingDomainService.WireEdge(edgeHosts)
			go edgeHosts.Start(ctx)
		}
		// A linked self-hosted instance can have Warmbly Cloud serve a redirect instead.
		sendingDomainService.WireCloud(cloudLinkService)
		cloudLinkService.OnDisconnect(sendingDomainService.MarkCloudUnlinked)
		go sendingDomainService.StartSweep(ctx)

		mailhostDetector := mailhost.NewDetector(nil, nil, mailboximport.NewRedisDetectionCache(cache))
		if !config.MailhostISPDB() {
			mailhostDetector.WithoutISPDB()
		}
		mailboxImportService = mailboximport.NewService(mailboximport.Deps{
			Repo:      repository.NewMailboxImportRepository(primaryDB),
			Emails:    emailService,
			Mailboxes: emailRepostory,
			Tags:      tagRepostory,
			Cipher:    cipherService,
			Detector:  mailhostDetector,
			Allowance: organizationService,
			Asker:     typeSafeAsker(typeSafeClient),
			Warmup:    tasksService,
			Auditor:   auditService,
			Publisher: streamingPublisher,
			Delegator: delegationService,
			Vendors:   vendorConnService,
			Domains:   sendingDomainService,
			GoogleSignin: func() bool {
				return config.GoogleOAuthConnect() && oauth2Cfg.InboxAuthorization.Google != nil &&
					oauth2Cfg.InboxAuthorization.Google.ClientID != ""
			},
		})
		emailService.WireImportSignin(mailboxImportService)
		// Mailbox profile photos: read through grants and vendors here, and at a Microsoft connect.
		if s3ForHandler != nil {
			mailboxAvatars := mailboxavatar.New(repository.NewMailboxAvatarRepository(primaryDB), s3ForHandler, delegationService, vendorConnService)
			emailService.WireAvatars(mailboxAvatars)
			// A purchased mailbox's chosen photo shows in the dashboard as soon as it connects.
			storeService.WireAvatars(mailboxAvatars)
			go mailboxAvatars.Start(ctx)
		}
		vendorConnService.SetImporter(mailboxImportService)
		toolMigrationService.WireMailboxes(mailboxImportService)
		vendorConnService.WireSigninSwitch(auditService, func(ctx context.Context) bool {
			return instanceSettings == nil || instanceSettings.AutoVendorReconnect(ctx)
		})
		if storeService != nil {
			// Store domains are a vendor too: their tracking CNAME and forwarding go through the store's DNS.
			sendingDomainService.WireVendors(sendingdomain.Vendors{vendorConnService, store.DomainVendor{S: storeService}})
			storeService.WireSendingDomains(sendingDomainService)
		} else {
			sendingDomainService.WireVendors(vendorConnService)
		}
		go vendorConnService.StartReconnect(ctx)
		go vendorConnService.StartGraphKitAutoAdd(ctx)
		go graphKitWorkspaceService.Start(ctx, socialServiceForHandler, vendorConnService)
		go mailboxImportService.Start(ctx)
		tasksService.SetAISearch(aiSearch)
		// Research-mode AI variables run a bounded web-research agent over the
		// shared tool registry at send time.
		tasksService.SetAITools(aiToolRegistry)
		// Warmup sends obey the same sending-domain authentication gate as cold
		// sends, so an unauthenticated mailbox cannot keep warming against the
		// shared pool's reputation.
		if instanceSettings != nil {
			tasksService.SetDomainAuthPolicy(instanceSettings)
		}
		if cloudLinkService != nil {
			tasksService.SetCloudLink(cloudLinkService)
		}
		if uniboxService != nil {
			tasksService.SetSentCopies(uniboxService)
		}
		// {{form_link:...}} markers in campaign copy resolve to per-recipient
		// personalized form URLs at send time.
		tasksService.SetFormLinks(formService)
		if w, ok := poolLinkService.(interface {
			WireScheduler(poollink.WarmupScheduler)
		}); ok {
			w.WireScheduler(tasksService)
		}
		// Stops Cloud warmup on mailboxes of links revoked before revocation stopped it; a no-op once complete.
		if j, ok := poolLinkService.(interface{ StopDetachedWarmup(context.Context) error }); ok {
			go jobrun.Loop(ctx, "pool_link_detached_warmup_stop", 10*time.Minute, true, j.StopDetachedWarmup)
		}

		// Admin outreach composer — sends from the platform mailer
		// (SES/SMTP) with a configurable Reply-To, audits every send.
		adminOutreachRepo := repository.NewAdminOutreachRepository(primaryDB.Pool)
		adminOutreachService = adminoutreach.NewService(
			adminOutreachRepo,
			userRepostory,
			organizationRepository,
			emailNotificationService,
		)

		folderService = group.NewService(folderRepostory)
		tagService = group.NewService(tagRepostory)
		categoryService = group.NewService(categoryRepostory)

		// Start trial expiration job in background. Only meaningful with Stripe
		// billing: self-host unlocks every feature regardless of trial state, so
		// there is nothing to expire and no upgrade to nudge toward.
		if config.BillingProvider() == "stripe" {
			trialExpirationJob := jobs.NewTrialExpirationJobWithDB(subscriptionRepository, primaryDB.Pool, emailNotificationService)
			trialExpirationJob.WireNotifier(notificationService)
			trialScheduler := jobs.NewTrialExpirationScheduler(trialExpirationJob, 1*time.Hour)
			go trialScheduler.Start(ctx)
			if balanceService != nil {
				go balanceService.Start(ctx)
			}
		}

		// Local task dispatcher (TASKS_PROVIDER=local): the in-process poller
		// that fires due tasks by id. Started here, once tasksService exists to
		// handle them. Under gcloud this stays nil (the webhook drives dispatch).
		if localTasks != nil {
			go localTasks.Run(ctx, func(taskID string) error {
				if xerr := tasksService.HandleTask(&proto.ProcessTask{TaskId: taskID}); xerr != nil {
					log.Printf("local task dispatch failed for %s: %v", taskID, xerr)
					return xerr
				}
				return nil
			})
		}

		// Warmup reconciler: seed/repair warmup chains for mailboxes that are
		// warming or backing a live campaign (the health-check lane). This is
		// the bootstrap — enabling warmup or starting a campaign doesn't itself
		// enqueue the first warmup task.
		go tasksService.StartWarmupReconciler(ctx, time.Minute)
		// Premium pool: fill each workspace's slots with its mailboxes that clear the bar.
		go jobrun.Loop(ctx, "premium_pool_sweep", 15*time.Minute, true, premiumPoolService.Sweep)
		go jobs.NewWarmupOperationsJob(warmupRepository, taskRepository, cache, opsNotifier).Start(ctx)

		// Tracking-domain sweep: re-resolve every custom tracking domain hourly,
		// re-checking each at most daily. Verification used to happen once on
		// save and never again, so a record that propagated an hour later stayed
		// "pending" until somebody pressed a button, and one that later broke
		// kept every tracked link pointed at a host that no longer answers.
		go emailService.StartTrackingDomainSweep(ctx, 1*time.Hour, 24*time.Hour)

		// Campaign reconciler: re-seed active campaigns whose self-perpetuating
		// task chain died (a swallowed enqueue, a worker bounce mid-tick, or a
		// crash between send and enqueue). Campaigns have no other bootstrap once
		// started, so without this a stranded campaign stops sending forever.
		go tasksService.StartCampaignReconciler(ctx, 5*time.Minute)

		// Manual send recovery: a unibox send whose execution stopped after its
		// claim but before its reservation runs again, or fails and says so.
		go tasksService.StartManualSendRecovery(ctx, time.Minute)

		// Send-plan snapshotter: walk every active campaign's send plan on an
		// interval and store it, so GET /campaigns/:id/send-plan serves a stored
		// snapshot instead of running the planner (lead supply, per-mailbox
		// history) on the request. A no-op without the snapshot store or planner.
		if campaignService != nil {
			interval, maxAge := sendPlanSnapshotTiming()
			go campaignService.StartSendPlanSnapshotter(ctx, interval, maxAge)
		}

		// Segment-linked campaigns: enrol contacts that drifted into a linked
		// segment (date windows, engagement counters, nested segments) that
		// the write-path syncs cannot see.
		if segmentService != nil {
			go segmentService.StartCampaignSegmentSync(ctx, 2*time.Minute)
		}

		// Loops that keep their place in memory run on one backend at a time, the
		// same one for as long as it holds the lock, so a fleet of replicas does
		// the work once instead of once per replica.
		elector := leader.New(primaryDB, "backend")

		// The worker Auto Scaling Group joins with the token in this parameter; unset on every other deployment.
		if parameter := fleetjoin.Parameter(); parameter != "" && fleetNodeService != nil {
			elector.Go("fleet_join_token", func(ctx context.Context) {
				if err := fleetjoin.Run(ctx, fleetNodeService, parameter, fleetjoin.KMSKey()); err != nil {
					log.Printf("Warning: fleet join token renewal disabled: %v", err)
				}
			})
		}

		// The worker Auto Scaling Group's cap, adjustable from the admin panel; unset on every other deployment.
		if group := fleetscale.GroupName(); group != "" {
			svc, err := fleetscale.New(ctx, group)
			if err != nil {
				log.Printf("Warning: fleet autoscaling disabled: %v", err)
			} else {
				fleetScale = svc
				elector.Go("fleet_scale_cap", func(ctx context.Context) { fleetscale.Watch(ctx, svc) })
			}
		}

		// Worker reconciler: assign + (re)load every active mailbox onto its
		// worker. Workers hold accounts in memory only, so this is what makes a
		// freshly onboarded account send/sync and re-seeds a restarted worker.
		elector.Go("worker_reconciler", func(ctx context.Context) { emailService.StartWorkerReconciler(ctx, 60*time.Second) })

		// Unibox search backfill: record the searchable text of messages synced
		// before bodies were indexed, so search covers the whole archive and not
		// just new mail. Walks the table once, then returns.
		elector.Go("unibox_body_backfill", uniboxService.StartBodyTextBackfill)
		elector.Go("message_body_reader", func(ctx context.Context) {
			settings.RecordMessageBodyReader(ctx, primaryDB, serving)
		})
		if config.SupportsPostgresMessageBodies() {
			elector.Go("mailbox_body_backfill", uniboxService.StartMailboxBodyBackfill)
		}

		// Writes every active campaign's first-email AI copy ahead of its send, like a generated column.
		if leadReviewService != nil {
			elector.Go("lead_ai_write_ahead", leadReviewService.StartAIWriteAhead)
		}

		// Automation signing secrets live in each connection's sealed config.
		if m, ok := integrationServiceForHandler.(interface{ StartSigningSecretMigration(context.Context) }); ok {
			elector.Go("signing_secret_migration", m.StartSigningSecretMigration)
		}
		// Inbound URL secrets are sealed with the org DEK; this seals any a writer stored without that copy.
		if m, ok := integrationServiceForHandler.(interface{ StartInboundSecretSealing(context.Context) }); ok {
			elector.Go("inbound_secret_sealing", m.StartInboundSecretSealing)
		}
		if appleGrants != nil {
			elector.Go("apple_sign_in_revocation", appleGrants.Start)
		}
		go elector.Run(ctx)

		// Danger zone: schedule + execute delayed deletions (orgs, accounts).
		dangerZoneRepository := repository.NewDangerZoneRepository(primaryDB.Pool)
		dangerZoneService = dangerzone.NewService(
			dangerZoneRepository,
			organizationRepository,
			userRepostory,
			emailNotificationService,
			eventsPublisher,
			os.Getenv("FRONTEND_BASE_URL"),
			dangerZoneBilling(stripeService),
		)
		dangerZoneJob := jobs.NewDangerZoneJob(dangerZoneService)

		// Resellers: managed workspaces, their people and their events.
		partnerDeps := partner.Deps{
			Repo: repository.NewPartnerRepository(primaryDB.Pool), Orgs: organizationRepository, Counts: organizationService,
			Balances: creditRepository, APIKeys: apiKeyService, Sessions: tokenService, Bans: userRepostory,
			Deletions: dangerZoneService, Audit: auditService, Codes: portalhandoff.RedisStore{Cache: cache}, Cache: cache,
			Seeders: []func(context.Context, uuid.UUID){inboxtag.SeedLabels(repository.NewTagCategoryStore(primaryDB.Pool))},
		}
		if credEncrypter != nil {
			partnerDeps.Sealer = credEncrypter
		}
		partnerService = partner.NewService(partnerDeps)
		aiMailboxLock = handler.MailboxLock(partnerService, storeService)
		feature.WithPartnerHold(featureGateService, partnerService)
		// A partner-managed workspace buys through its partner, so the store is off there.
		storeService.WireManaged(store.ManagedBy(partnerService.IsPartnerManaged))
		go jobrun.Loop(ctx, "partner_webhooks", 5*time.Second, true, partnerService.DeliverDue)
		go jobrun.Loop(ctx, "partner_deleted_sweep", 10*time.Minute, true, partnerService.SweepDeleted)
		// The mailbox half: attach, per-mailbox enablement, connect links, usage and the group brand.
		partnerMailboxes := partner.MailboxDeps{
			Repo: repository.NewPartnerMailboxRepository(primaryDB.Pool), Emails: emailService, Accounts: emailRepostory,
			Warmup: tasksService, Credits: creditService,
		}
		if delegationService != nil {
			partnerMailboxes.Delegator = delegationService
			partnerMailboxes.Consents = delegationService
			delegationService.WireConsentWaker(partnerService.WakeMicrosoftConsent)
		}
		if connectLinkService != nil {
			partnerMailboxes.Links = connectLinkService
			// The store's sign-in links first, then the partner API's (each ignores the other's links).
			connectLinkService.WirePartnerLinks(store.PartnerLinksChain{storeService.SignInLinks(), partnerService})
		}
		if customHosts != nil {
			partnerMailboxes.Portals = customHosts
		}
		if brandService != nil {
			partnerMailboxes.BrandsChanged = brandService.Resolver().InvalidateAll
			brandService.Resolver().WireGroups(partnerService)
		}
		partnerService.WireMailboxes(partnerMailboxes)
		if delegationService != nil {
			// One token source for purchased Google mailboxes: a partner's callback for what it attached, else the store.
			tokens := partner.TokenRouter{Partners: partnerService}
			if storeService != nil {
				tokens.Fallback = storeService
			}
			delegationService.WirePurchasedTokens(tokens)
		}
		go jobrun.Loop(ctx, "partner_mailboxes", 20*time.Second, true, partnerService.SyncMailboxes)
		go jobrun.Loop(ctx, "partner_connects", 10*time.Second, true, partnerService.ConnectDue)
		go jobrun.Loop(ctx, "partner_portals", 5*time.Minute, true, partnerService.CheckPortals)
		go jobrun.Loop(ctx, "partner_statements", time.Hour, true, partnerService.CloseStatements)
		dangerZoneScheduler := jobs.NewDangerZoneScheduler(dangerZoneJob, 1*time.Hour)
		go dangerZoneScheduler.Start(ctx)

		// Finish deleting a mailbox: revoke its OAuth grant at Google, and
		// remove the message bodies it synced from the blob store. Both
		// outlive the transaction that deleted the rows, so both are queued by
		// it and worked off here. A minute, because this is the "delete my
		// data" path and the provider's clock is the one that matters.
		go jobs.NewMailboxErasureJob(
			repository.NewMailboxErasureRepository(primaryDB),
			s3,
			credEncrypter,
		).WithOrganizationKeys(cipherService).Start(ctx, 1*time.Minute)

		// Finish deleting a workspace: remove the campaign attachments and
		// email images it left in the blob store, recorded by the delete.
		go jobs.NewWorkspaceObjectErasureJob(
			repository.NewWorkspaceObjectErasureRepository(primaryDB),
			s3,
		).Start(ctx, 1*time.Minute)

		// Workspace archives: export a whole organization to a portable file
		// and import one back, so a workspace can move between instances.
		// It needs both key domains — the instance credential key for mailbox
		// credentials and the org DEK for everything else — because neither is
		// portable and both have to be re-keyed on the way through.
		orgTransferService = orgtransfer.NewService(
			repository.NewOrgTransferRepository(primaryDB),
			cipherService,
			credEncrypter,
			s3,
			orgtransfer.InstanceInfo{
				PublicURL:  os.Getenv("APP_URL"),
				AppVersion: os.Getenv("APP_VERSION"),
			},
		)
		orgTransferJob := jobs.NewOrgTransferJob(orgTransferService)
		orgTransferScheduler := jobs.NewOrgTransferScheduler(orgTransferJob, 1*time.Hour)
		go orgTransferScheduler.Start(ctx)

		// Prune audit entries past the retention window. Bounding the trail's
		// age also bounds how long PII is retained, so the window is an
		// instance setting and is read on every pass. auditRepository is
		// constructed earlier (before authService).
		auditRetentionJob := jobs.NewAuditRetentionJob(auditRepository).WireRetention(instanceSettings)
		auditRetentionScheduler := jobs.NewAuditRetentionScheduler(auditRetentionJob, 6*time.Hour)
		go auditRetentionScheduler.Start(ctx)

		// Feeds, logs and finished bookkeeping rows past their windows, in batches.
		go jobs.NewTableRetentionJob(repository.NewTableRetentionRepository(primaryDB.Pool), instanceSettings).Start(ctx, 6*time.Hour)

		// Website tracking: the snippet's settings, the ingest path the tracking
		// service forwards page views to, and the per-workspace retention sweep
		// that keeps the window promised on the settings page.
		websiteTrackingRepo := repository.NewWebsiteTrackingRepository(primaryDB.Pool)
		websiteTrackingService = websitetracking.NewService(websiteTrackingRepo, geoloc, streamingPublisher)
		go jobs.NewWebsiteTrackingRetentionJob(websiteTrackingRepo).Start(ctx, 6*time.Hour)

		// Warmup content generator: tops the AI thread bank up toward the
		// admin-configured per-pool/segment targets. The internal cadence gate
		// honours the admin's cadence_hours; it no-ops when generation is
		// disabled or unconfigured.
		warmupGenerationJob := jobs.NewWarmupGenerationJob(warmupContentService, warmupContentRepo)
		warmupGenerationScheduler := jobs.NewWarmupGenerationScheduler(warmupGenerationJob, 30*time.Minute)
		go warmupGenerationScheduler.Start(ctx)

		// Warmup batch poller: reconciles in-flight OpenAI Batch API generation
		// jobs (~50% cheaper, async up to 24h), ingesting completed batches into
		// the content bank and marking failed/expired/cancelled ones. No-ops when
		// generation is unconfigured or there are no active batch jobs.
		warmupBatchPoller := jobs.NewWarmupBatchPoller(warmupContentService, 5*time.Minute)
		go warmupBatchPoller.Start(ctx)

		// Pre-send verification runs here, never on a worker (a sending IP).
		// The HELO host must be a public FQDN or the probe declines to run.
		emailVerifier := emailverify.New(emailverify.Config{
			HeloHost: emailVerifyHeloHost(),               // e.g. verify.warmbly.com
			MailFrom: os.Getenv("EMAIL_VERIFY_MAIL_FROM"), // e.g. verify@warmbly.com
		})
		// Org key first, operator key second, built-in check last.
		emailVerifyService = emailverifyapp.NewService(contactRepostory, emailverifyapp.Options{
			Builtin:                    emailVerifier,
			BuiltinReady:               emailVerifier.ProbeReady(),
			Providers:                  integrationServiceForHandler,
			PlatformMillionVerifierKey: os.Getenv("EMAIL_VERIFY_MILLIONVERIFIER_API_KEY"),
		})
		verificationEvidence := emailverifyapp.NewEvidence(repository.NewVerificationEvidenceRepository(primaryDB))
		emailVerifyService.SetEvidence(verificationEvidence)
		if aware, ok := contactService.(contact.VerificationAware); ok {
			aware.WireVerification(emailVerifyService)
		}
		if advancedService != nil {
			if aware, ok := advancedService.(advanced.EvidenceAware); ok {
				aware.WireEvidence(verificationEvidence)
			}
		}
		go jobs.NewDeliveryEvidenceJob(verificationEvidence, 15*time.Minute, 2000).Start(ctx)
		if contactService != nil {
			contactImportService = contactimport.NewService(contactimport.Deps{
				Repo:      repository.NewContactImportRepository(primaryDB),
				Contacts:  contactService,
				Publisher: streamingPublisher,
				Events:    webhookServiceForHandler,
				// New addresses are checked right away rather than on the next tick.
				Kicked: emailVerifyService.Kick,
			})
			go contactImportService.Run(ctx)
		}
		go toolMigrationService.Run(ctx)
		if contactService != nil {
			// The lead finder's keyed providers read the workspace's own key first,
			// then the operator's; OpenStreetMap needs none.
			leadfinder.RegisterKeyChecks(integrationServiceForHandler)
			leadFinderServiceForHandler = leadfinder.NewService(leadfinder.Deps{
				Repo:         repository.NewLeadFinderRepository(primaryDB.Pool),
				Integrations: integrationServiceForHandler,
				Contacts:     contactService,
				Verifier:     emailVerifyService,
				Credits:      creditService,
				Audit:        auditService,
				Reader:       webReader,
				WebSearch:    aiSearch,
				WorkspaceSearch: func(ctx context.Context, orgID uuid.UUID) generation.SearchClient {
					if mcpService == nil {
						return nil
					}
					return mcpService.WebSearch(ctx, orgID)
				},
				Config: leadfinder.Config{
					OverpassURL:   cfg.GetStringOptional(ctx, "LEAD_FINDER_OVERPASS_URL", "lead_finder/overpass_url", ""),
					GeocoderURL:   cfg.GetStringOptional(ctx, "LEAD_FINDER_GEOCODER_URL", "lead_finder/geocoder_url", ""),
					MapStyleLight: cfg.GetStringOptional(ctx, "LEAD_FINDER_MAP_STYLE_URL", "lead_finder/map_style_url", ""),
					MapStyleDark:  cfg.GetStringOptional(ctx, "LEAD_FINDER_MAP_STYLE_DARK_URL", "lead_finder/map_style_dark_url", ""),
					GoogleKey:     cfg.GetSecretOptional(ctx, "LEAD_FINDER_GOOGLE_PLACES_API_KEY", "lead_finder/google_places_api_key", ""),
					FoursquareKey: cfg.GetSecretOptional(ctx, "LEAD_FINDER_FOURSQUARE_API_KEY", "lead_finder/foursquare_api_key", ""),
					OutscraperKey: cfg.GetSecretOptional(ctx, "LEAD_FINDER_OUTSCRAPER_API_KEY", "lead_finder/outscraper_api_key", ""),
				},
			})
			go jobrun.Loop(ctx, "lead_enrichment_runs", time.Minute, true, leadFinderServiceForHandler.RunPendingEnrichment)
			if socialServiceForHandler != nil {
				// A LinkedIn import with find_emails looks addresses up through the lead finder.
				socialServiceForHandler.WireFinder(leadFinderServiceForHandler)
			}
		}

		// HubSpot as the workspace CRM: write-through for the CRM service, the
		// activity sink, and the outbox for automation-written records. The
		// consumer drains the outbox and runs the pull.
		hubspotService = hubspot.New(hubspot.Deps{
			Repo:         repository.NewCRMProviderRepository(primaryDB.Pool),
			CRM:          crmRepository,
			Tokens:       integrationServiceForHandler,
			Contacts:     contactRepostory,
			Holds:        campaignProgressRepository,
			Suppress:     advancedRepository,
			Importer:     hubspotImporter(contactImportService),
			Leads:        contactService,
			Realtime:     streamingPublisher,
			Cache:        cache,
			AppURL:       os.Getenv("APP_URL"),
			ClientSecret: strings.TrimSpace(os.Getenv("HUBSPOT_OAUTH_CLIENT_SECRET")),
		})
		// Pipedrive as the workspace CRM: the same shape on Pipedrive's records,
		// plus per-connection webhooks registered when a workspace switches.
		pipedriveService = pipedrive.New(pipedrive.Deps{
			Repo:         repository.NewCRMProviderRepository(primaryDB.Pool),
			CRM:          crmRepository,
			Tokens:       integrationServiceForHandler,
			Contacts:     contactRepostory,
			Holds:        campaignProgressRepository,
			Suppress:     advancedRepository,
			Importer:     pipedriveImporter(contactImportService),
			Leads:        contactService,
			Realtime:     streamingPublisher,
			Cache:        cache,
			AppURL:       os.Getenv("APP_URL"),
			PublicURL:    config.BackendPublicURL(),
			ClientSecret: strings.TrimSpace(os.Getenv("PIPEDRIVE_OAUTH_CLIENT_SECRET")),
		})
		crmModes = crmmode.New(repository.NewCRMProviderRepository(primaryDB.Pool), integrationServiceForHandler,
			hubspotService, pipedriveService)
		crmService.AddExternal(hubspotService)
		crmService.AddExternal(pipedriveService)
		integrationServiceForHandler.SetCRMModeCheck(crmModes.Mode)
		webhookServiceForHandler.WireRecordSink(hubspotService.OnEvent)
		webhookServiceForHandler.WireRecordSink(pipedriveService.OnEvent)

		autoReplies := inboxagent.Delivery{
			Queue: repository.AutomaticReplies{DB: primaryDB.Pool}, Orgs: organizationRepoForHandler,
			Drafts: aiDraftRepo, Tags: inboxTagRepository, Policy: repository.NewAgentAutonomyRepository(primaryDB),
			Feature: featureGateService, Sender: emailSendService, Audit: auditService, CRM: crmService,
		}
		go jobrun.Loop(ctx, "inbox_automatic_replies", 5*time.Second, true, autoReplies.Drain)
		archiveQueue := repository.NewArchiveQueue(primaryDB.Pool)
		go jobrun.Loop(ctx, "unibox_thread_updates", 2*time.Second, true, func(ctx context.Context) error {
			return uniboxRepository.DrainThreadUpdates(ctx, streamingPublisher.PublishThreadUpdate)
		})
		go jobrun.Loop(ctx, "unibox_archives", 2*time.Second, true, func(ctx context.Context) error {
			return archiveQueue.Drain(ctx, webhookServiceForHandler.AdmitArchive, integrationServiceForHandler.RunArchiveAction)
		})
		if advancedService != nil {
			advancedService.WireCRMOutbox(crmModes)
		}
		emailVerifyService.SetVerdictHook(func(ctx context.Context, orgID uuid.UUID) {
			if campaignService != nil {
				campaignService.ResumeVerificationPaused(ctx, orgID)
			}
			// Verdicts land outside any request; feed the audit spine by hand.
			if streamingPublisher != nil {
				streamingPublisher.PublishAuditCreated(ctx, orgID, uuid.Nil, "verify", string(models.AuditEntityContact), nil)
				streamingPublisher.PublishAuditCreated(ctx, orgID, uuid.Nil, "verify", string(models.AuditEntityCampaign), nil)
			}
		})
		emailVerificationJob := jobs.NewEmailVerificationJob(emailVerifyService, config.VerificationBatchSize)
		emailVerificationScheduler := jobs.NewEmailVerificationScheduler(emailVerificationJob, time.Duration(config.VerificationIntervalSeconds)*time.Second)
		go emailVerificationScheduler.Start(ctx)

		// Auto-pause guardrails: pause any active campaign whose bounce,
		// complaint, or reply rate has left the band its owner set. Fifteen
		// minutes is fast enough that a campaign cannot do much damage inside
		// one window at the platform's per-mailbox defaults. The same tick
		// prunes expired daily sending plans.
		guardrailService := guardrail.NewService(
			repository.NewGuardrailRepository(primaryDB.Pool),
			campaignLogRepository,
			auditService,
			notificationService,
		)
		guardrailJob := jobs.NewGuardrailJob(guardrailService, behaviorRepository)
		guardrailScheduler := jobs.NewGuardrailScheduler(guardrailJob, 15*time.Minute)
		go guardrailScheduler.Start(ctx)

		// Inbox placement tests: a template or campaign step rendered as the
		// campaign would send it, one paced task per seed, read back from each
		// seed's synced mail by Message-ID.
		placementRepository = repository.NewPlacementRepository(primaryDB)
		placementDeps := placement.Deps{
			Repo:      placementRepository,
			Warmup:    warmupRepository,
			Emails:    emailRepostory,
			Campaigns: campaignRepostory,
			Contacts:  contactRepostory,
			Tasks:     taskRepository,
			Scheduler: tasksClient,
			Policy:    instanceSettings,
			Gate:      featureGateService,
			Notifier:  notificationService,
			Mailboxes: emailService,
			Pauser:    guardrailService,
			Batches:   repository.NewPlacementBatchRepository(primaryDB),
		}
		if streamingPublisher != nil {
			placementDeps.Publisher = streamingPublisher
		}
		if creditService != nil {
			placementDeps.Credits = creditService
		}
		// A self-hosted instance borrows Warmbly Cloud's panel through its link;
		// the hosted product is the cloud and runs its own.
		if config.SelfHosted() && cloudLinkService != nil {
			placementDeps.Cloud = cloudLinkService
		}
		placementService = placement.NewService(placementDeps)
		aitools.RegisterPlacementTools(aiToolRegistry, placementService, auditService)
		tasksService.SetPlacement(placementRepository)
		emailService.WireSeedScope(placementRepository)
		go jobs.NewPlacementPoller(placementService, 30*time.Second).Start(ctx)

		// Advisor. Detection is deterministic Go over a per-org snapshot and
		// always runs; the narrator is optional and only rewrites the card copy,
		// so an install with no LLM provider still gets every recommendation.
		// Fixes execute through the AI tool registry as the invoking member, so
		// the Advisor can never apply a change that member could not make by
		// hand. Registering its read tools here (rather than in BuildRegistry)
		// closes the loop between the two without an import cycle.
		advisorRepository = repository.NewAdvisorRepository(primaryDB)
		var advisorNarrator *advisor.Narrator
		if aiProvider != nil {
			advisorNarrator = advisor.NewNarrator(
				aiProvider,
				aiagent.NewVoicePreamble(organizationService),
				advisorTier{featureGateService},
				advisorRepository,
			)
		}
		// The agent fix reuses the assistant's provider, tool registry, and
		// credit meter, so a finding a settings change cannot resolve (broken
		// copy, a list full of shared inboxes) still has a way to be fixed.
		var advisorAgent *advisor.AgentDeps
		if aiProvider != nil {
			advisorAgent = &advisor.AgentDeps{
				Agent:   aiProvider,
				Tools:   aiToolRegistry,
				Credits: creditService,
				Tier:    advisorTier{featureGateService},
			}
		}
		advisorService = advisor.NewService(advisorRepository, aiToolRegistry, advisorNarrator, auditService,
			advisorMembers{organizationService}, advisorAgent,
			// Normalized: the CNAME value the advisor hands over has to be the
			// bare host, whatever shape TRACKING_DOMAIN was set in.
			advisor.WithTrackingHost(config.TrackingHostname()),
			advisor.WithCampaignExperiments(advancedService),
			advisor.WithAutomation(repository.NewAgentAutonomyRepository(primaryDB), notificationService),
			// So the domain-auth finding reports this install's actual gate
			// (enforced or not, and the grace window) instead of a default one.
			advisor.WithDomainAuthPolicy(instanceSettings),
			// So the warmup findings never ask a plan without warmup to turn it on.
			advisor.WithWarmupAccess(featureGateService),
			// A self-host warms only among its own mailboxes, so missing warmup is advice there, not an alarm.
			advisor.WithSelfHosted(config.SelfHosted()))
		aitools.RegisterAdvisorTools(aiToolRegistry, advisorService, aitools.CampaignOptimization{Campaigns: campaignService, Audit: auditService, Experiments: advancedService})
		go (&advisor.Runner{Repo: advisorRepository, Service: advisorService}).Run(ctx)

		addr = apiCfg.Hostname
		ginMode = apiCfg.GinMode
		websocketURI = apiCfg.WebsocketURI
		allowedOrigins = apiCfg.AllowedOrigins

		// Infrastructure liveness probes for the admin System Status page.
		// Wired here because the concrete clients live in this scope.
		systemChecker = sysstatus.New()
		systemChecker.Add("postgres", func(ctx context.Context) error { return primaryDB.Ping(ctx) })
		systemChecker.Add("redis", func(ctx context.Context) error { return cache.Ping(ctx).Err() })
		switch bus.Name() {
		case "kafka":
			systemChecker.Add("kafka", sysstatus.TCPCheck(kafkaBootstrapServers, "9092"))
		case "nats":
			systemChecker.Add("nats", sysstatus.TCPCheck(getenvDefault("NATS_URL", "nats://localhost:4222"), "4222"))
		}
		if sr := os.Getenv("SCHEMA_REGISTRY_URL"); sr != "" {
			systemChecker.Add("schema-registry", sysstatus.HTTPCheck(strings.TrimRight(sr, "/")+"/subjects"))
		}
		if hu := wsHealthURL(websocketURI); hu != "" {
			systemChecker.Add("realtime", sysstatus.HTTPCheck(hu))
		}
		if v := os.Getenv("TRACKING_SERVICE_URL"); v != "" {
			systemChecker.Add("tracking", sysstatus.HTTPCheck(strings.TrimRight(v, "/")+"/health"))
		}
	}

	monitoringRepo := repository.NewMonitoringRepository(instanceChecksDB)
	var syncStaleAfter func(context.Context) time.Duration
	if instanceSettings != nil {
		syncStaleAfter = func(ctx context.Context) time.Duration {
			return 2 * time.Duration(instanceSettings.SyncBudget(ctx).FullCheckMaxMinutes) * time.Minute
		}
		monitoringRepo.WireSyncStaleAfter(syncStaleAfter)
	}
	monitoringSources := append(monitoringRepo.Sources(), monitoringRepo.BrokerSources(monitoringBus)...)
	monitoringSources = append(monitoringSources, monitoring.UnobservedSources()...)
	monitoringService := monitoring.New(monitoringSources)

	// The facts only boot knows, handed to the configuration and health pages so
	// they report what this process actually resolved rather than re-reading the
	// environment and drifting from it.
	instanceRuntime := &instanceconfig.Runtime{
		CORSOrigins:       splitList(os.Getenv("CORS_ALLOW_ORIGINS")),
		WebAuthnRPID:      os.Getenv("WEBAUTHN_RP_ID"),
		WebAuthnRPOrigins: splitList(os.Getenv("WEBAUTHN_RP_ORIGINS")),
		OIDCRedirectURL:   oidcRedirectURL(),
		OIDCConfigured:    oidcLogin != nil,
		OIDCDiscoveryErr:  oidcDiscoveryErr,
		MailTransportKind: mailTransportKind(mailTransport),
		MailDelivers:      mailTransport != nil && mailTransport.Delivers,
		PasskeysUsable:    passkeysUsable,
		InsecureDefaults:  insecureDefaultsInUse,
		Policy:            authPolicy,
		WebsocketURL:      os.Getenv("WEBSOCKET_URL"),
	}
	checkDeps := instancecheck.Deps{
		Runtime:   instanceRuntime,
		Transport: mailTransport,
		Policy:    authPolicy,
		DB:        instanceChecksDB,
		Cache:     authCache,
		Updates:   updatesService,

		SyncStaleAfter: syncStaleAfter,
	}
	if storeService != nil {
		checkDeps.Store = storeService
	}
	instanceChecks := instancecheck.New(checkDeps)

	h := &handler.Handler{
		AuthService:           authService,
		PartnerProgram:        partnerProgram,
		ExternalAuthProviders: externalAuthProviders,

		MailDelivers:     mailTransport != nil && mailTransport.Delivers,
		MailTransport:    mailTransportKind(mailTransport),
		MailTransportRef: mailTransport,
		BootstrapService: bootstrapService,
		PasskeysUsable:   passkeysUsable,

		PostHogProxyEnabled: postHogProxyEnabled,

		InstanceRuntime:  instanceRuntime,
		InstanceChecks:   instanceChecks,
		InstanceSettings: instanceSettings,
		Monitoring:       monitoringService,
		OpsNotifier:      opsNotifier,

		PoolLinkService:   poolLinkService,
		CloudLinkService:  cloudLinkService,
		CLIAuthService:    cliAuthService,
		AdminDevice:       adminDevice,
		NodeLogs:          nodelogs.New(authCache),
		BrokerDiagnostics: monitoringBus,

		TokenService:         tokenService,
		PasskeyService:       passkeyService,
		AppAttestService:     appAttestService,
		UserService:          userService,
		EmailService:         emailService,
		MailboxImportService: mailboxImportService,
		ContactImportService: contactImportService,
		ToolMigrations:       toolMigrations,
		DelegationService:    delegationService,
		VendorConnService:    vendorConnService,
		SendingDomainService: sendingDomainService,
		CampaignService:      campaignService,
		AnalyticsService:     analyticsService,
		RateLimitService:     rateLimitService,
		ContactService:       contactService,
		SegmentService:       segmentService,
		FormService:          formService,
		ConnectLinkService:   connectLinkService,
		ClientReportService:  clientReportService,
		SequenceService:      sequenceService,
		UniboxService:        uniboxService,

		FolderService:   folderService,
		TagService:      tagService,
		CategoryService: categoryService,

		TzService:              tzService,
		SocketService:          socketService,
		TasksService:           tasksService,
		NotificationService:    notificationService,
		TwoFAService:           twofaService,
		ViewPreferencesService: viewPreferencesService,

		// API Keys
		APIKeyService: apiKeyService,

		// Subscription & billing
		SubscriptionService:    subscriptionService,
		StripeService:          stripeService,
		PremiumPoolService:     premiumPoolService,
		DiscountService:        discountService,
		PlanOfferService:       planOfferService,
		MailboxConnectService:  mailboxConnectService,
		MailboxOAuthAppService: mailboxOAuthAppService,
		AgencyService:          agencyService,
		AgencyHomeService:      agencyHomeService,
		AgencyKeyService:       agencyKeyService,

		// Trial & feature gates
		TrialService:            trialService,
		FeatureGateService:      featureGateService,
		WorkerAssignmentService: workerAssignmentService,

		// Organization & IAM
		OrganizationService: organizationService,
		OrgRiskService:      orgRiskService,

		// CRM
		CRMService: crmService,
		HubSpot:    hubspotService,
		Pipedrive:  pipedriveService,
		CRMModes:   crmModes,

		// Teams
		TeamService: teamService,

		// Email send & templates
		TemplateService:  templateService,
		CrossOrgCopy:     crossOrgCopyService,
		EmailSendService: emailSendService,
		ComposeService:   composeService,

		// Admin
		AdminService:         adminService,
		AdminOutreachService: adminOutreachService,

		// SSH-managed worker lifecycle
		WorkerRepo:     workerRepoForHandler,
		UpdatesService: updatesService,

		// Notifications
		EmailNotificationService: emailNotificationService,

		// Advanced outreach controls
		AdvancedService:     advancedService,
		UnsubscribeLinks:    unsubSigner,
		AttachmentDownloads: attachmentDownloads,

		// Warmup health
		WarmupService:     warmupService,
		WarmupFilterTags:  warmupFilterTagRepository,
		WarmupRoutingRepo: warmupRoutingRepoForHandler,
		WebhookService:    webhookServiceForHandler,

		// Warmup content bank + offline AI generator
		WarmupContentRepo:    warmupContentRepo,
		WarmupContentService: warmupContentService,

		// AI writing assistant + credit ledger
		CreditService:            creditService,
		BalanceService:           balanceService,
		StoreService:             storeService,
		SocialService:            socialServiceForHandler,
		GraphKitWorkspaceService: graphKitWorkspaceService,
		WritingGenerator:         writingGenerator,
		AIProvider:               aiProvider,
		AIServices:               aiServices,
		TypeSafe:                 typeSafeAsker(typeSafeClient),
		AISearch:                 aiSearch,
		AITools:                  aiToolRegistry,
		AIAgentService:           aiAgentService,
		SlackService:             slackService,
		MailPush:                 mailPushSettings,
		MailPushWaker:            mailPushWaker,
		GmailPush:                mailpush.NewGmailPush(),
		ResearchService:          researchService,
		SkillsService:            skillsService,
		MCPService:               mcpService,
		AIDraftRepo:              aiDraftRepo,

		// Pre-send email verification
		EmailVerifyService: emailVerifyService,

		// Seed inbox-placement testing
		PlacementRepo:    placementRepository,
		PlacementService: placementService,

		BehaviorService:   behaviorService,
		AdvisorService:    advisorService,
		AdvisorRepository: advisorRepository,

		// Third-party integrations
		IntegrationService: integrationServiceForHandler,
		ContactRepo:        contactRepoForHandler,
		StreamingPublisher: streamingPublisher,

		// OAuth 2.1 authorization server
		OAuthService: oauthService,

		// Community app directory
		AppDirectoryService: appDirectoryService,

		// On-demand Google Sheets -> leads sync
		LeadSyncService: leadSyncServiceForHandler,

		// Native Salesforce sync
		SalesforceService:    salesforceServiceForHandler,
		ApolloService:        apolloServiceForHandler,
		CompanyEnrichService: companyEnrichServiceForHandler,
		ClayService:          clayServiceForHandler,
		LeadFinderService:    leadFinderServiceForHandler,

		WebsocketURI: websocketURI,

		// Object storage + direct repository handles for handlers
		// without a dedicated service layer (avatars, etc.).
		Storage:                s3ForHandler,
		EncryptedKeys:          encryptedKeys,
		KMS:                    kmsForHandler,
		EmailMessageMap:        emailMessageMapForHandler,
		EmailSyncState:         emailSyncStateRepository,
		WarmupDispatch:         warmupDispatchRepository,
		GrantRecovery:          grantRecoveryForHandler,
		TrackedLinks:           trackedLinkRepository,
		InboxTagRepo:           inboxTagRepository,
		UnsubscribeTickets:     unsubscribeLinkRepository,
		CustomDomains:          customDomainRepository,
		CustomHosts:            customHosts,
		BrandService:           brandService,
		PortalHandoffs:         portalHandoffService,
		Partners:               partnerService,
		WebsiteTrackingService: websiteTrackingService,
		UserRepo:               userRepoForHandler,
		OrgRepo:                organizationRepoForHandler,
		AttachmentRepo:         attachmentRepoForHandler,
		EmailImageRepo:         emailImageRepoForHandler,
		StorageBackendRepo:     storageBackendRepo,
		FleetNodeRepo:          fleetNodeRepo,
		FleetSettingsRepo:      fleetSettingsRepo,
		FleetNodes:             fleetNodeService,
		NodeScope:              nodeScopeService,
		KeyStatusDB:            keyStatusDB,

		// Danger zone
		DangerZoneService:  dangerZoneService,
		OrgTransferService: orgTransferService,

		// Admin System Status probes
		SystemChecker: systemChecker,

		// Admin operations pages.
		AdminSyncRepo:    adminSyncRepo,
		AdminSendsRepo:   adminSendsRepo,
		AdminFleetRepo:   adminFleetRepo,
		FleetScale:       fleetScale,
		AdminInsightRepo: adminInsightRepo,
		JobRuns:          jobRunRepo,
		WebhookRepo:      webhookRepoForHandler,

		// Organization-wide audit trail, backed by Postgres. The no-op
		// fallback (audit.NewNoOpService) remains for entrypoints without
		// a database.
		AuditService: auditService,
	}
	if leadReviewService != nil {
		h.LeadReview = leadReviewService
	}
	// Agency keys on the MCP server see the agency tools, migrations included.
	if agencyService != nil {
		h.AgencyTools = aitools.BuildAgencyRegistry(aitools.AgencyDeps{
			Agency: agencyService, Home: agencyHomeService, ToolMigrations: toolMigrations, Audit: auditService,
		})
	}

	m := &middleware.Handler{
		TokenService:        tokenService,
		APIKeyService:       apiKeyService,
		IdempotencyService:  idempotencyService,
		OrganizationService: organizationService,
		OAuthService:        oauthService,
		Cache:               authCache,
		PoolLinkService:     poolLinkService,
		AgencyKeys:          agencyKeyService,
		PortalClients:       portalClients,
		AgencyMembers:       agencyMembers,
	}
	if fleetNodeService != nil {
		m.NodeCredentials = fleetNodeService
	}

	oidcH := &middleware.OidcHandler{
		ServiceAccount: serviceAccount,
		KeySet:         keySet,
		AppEnv:         os.Getenv("APP_ENV"),
		Audience:       tasksWebhookURL,
	}

	log.Printf("Starting the backend on %s", addr)

	router := api.Run(h, m, oidcH, addr, ginMode, allowedOrigins)

	tlsListen, err := servetls.FromEnv(os.Getenv)
	if err != nil {
		log.Fatalf("Invalid TLS listener setting: %v", err)
	}
	srv, tlsSrv, err := tlsListen.Servers(addr, router)
	if err != nil {
		log.Fatalf("TLS listener: %v", err)
	}
	servers := []*http.Server{srv}
	srv.BaseContext = func(net.Listener) context.Context {
		close(serving)
		return context.Background()
	}
	if tlsSrv != nil {
		servers = append(servers, tlsSrv)
		if exp := servetls.Expiry(tlsSrv.TLSConfig); time.Until(exp) < 30*24*time.Hour {
			log.Printf("TLS listener certificate expires %s; replace it before then", exp.Format(time.RFC3339))
		}
	}

	for _, s := range servers {
		go func(s *http.Server) {
			if err := servetls.ListenAndServe(s); err != nil && err != http.ErrServerClosed {
				log.Fatalf("Server error: %v", err)
			}
		}(s)
		log.Println("Backend started on", s.Addr)
	}

	// Wait for interrupt signal for graceful shutdown
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	<-sigCh

	log.Println("Shutting down backend...")
	cancel()

	// Long enough for a mailbox connect in flight (two silent workers, then the
	// save) and for import rows already connecting; the platform must allow it
	// (RAILWAY_DEPLOYMENT_DRAINING_SECONDS, docker's stop_grace_period).
	const shutdownGrace = 45 * time.Second
	shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), shutdownGrace)
	defer shutdownCancel()

	var drained sync.WaitGroup
	if mailboxImportService != nil {
		drained.Add(1)
		go func() {
			defer drained.Done()
			if !mailboxImportService.Drain(shutdownCtx) {
				log.Println("Import rows still connecting at shutdown; they resume on the next instance")
			}
		}()
	}
	for _, s := range servers {
		if err := s.Shutdown(shutdownCtx); err != nil {
			log.Printf("Server shutdown error: %v", err)
		}
	}
	drained.Wait()

	log.Println("Backend stopped")
}

// emailVerifyHeloHost resolves the hostname the pre-send verifier announces in
// hubspotImporter keeps a missing import service a nil interface rather than
// a typed nil, so HubSpot list import reports itself unavailable.
func hubspotImporter(s *contactimport.Service) hubspot.Importer {
	if s == nil {
		return nil
	}
	return s
}

// pipedriveImporter is hubspotImporter for Pipedrive filter import.
func pipedriveImporter(s *contactimport.Service) pipedrive.Importer {
	if s == nil {
		return nil
	}
	return s
}

// analyticsHostFrom reduces APP_URL to a bare hostname. It is one of the three
// inputs to PostHog's cookieless hash, and PostHog reduces it further to the
// registrable root domain, which is what makes a visit to warmbly.com and the
// signup on app.warmbly.com one visitor.
func analyticsHostFrom(appURL string) string {
	appURL = strings.TrimSpace(appURL)
	if appURL == "" {
		return ""
	}
	u, err := url.Parse(appURL)
	if err != nil || u.Hostname() == "" {
		return ""
	}
	return u.Hostname()
}

// EHLO/HELO: the explicit setting first, else the host of APP_URL. Returns ""
// when neither is set, which makes the verifier skip the SMTP probe rather than
// greet remote servers with a name they will reject. A probe the operator
// turned off (config.EmailVerifySMTPProbe) takes the same path.
func emailVerifyHeloHost() string {
	if !config.EmailVerifySMTPProbe() {
		return ""
	}
	if h := strings.TrimSpace(os.Getenv("EMAIL_VERIFY_HELO_HOST")); h != "" {
		return h
	}
	if u, err := url.Parse(strings.TrimSpace(os.Getenv("APP_URL"))); err == nil {
		return u.Hostname()
	}
	return ""
}

func getenvDefault(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

// localTasksPollInterval is how often the in-process dispatcher scans for due
// tasks. Default 1s; override with TASKS_LOCAL_POLL_INTERVAL (a Go duration).
func localTasksPollInterval() time.Duration {
	d, err := time.ParseDuration(getenvDefault("TASKS_LOCAL_POLL_INTERVAL", "1s"))
	if err != nil || d <= 0 {
		return time.Second
	}
	return d
}

// sendPlanSnapshotTiming reads SEND_PLAN_SNAPSHOT_INTERVAL (default 1m) and
// SEND_PLAN_SNAPSHOT_MAX_AGE (default three intervals), both Go durations.
func sendPlanSnapshotTiming() (time.Duration, time.Duration) {
	interval, err := time.ParseDuration(getenvDefault("SEND_PLAN_SNAPSHOT_INTERVAL", "1m"))
	if err != nil || interval <= 0 {
		interval = time.Minute
	}
	maxAge, err := time.ParseDuration(os.Getenv("SEND_PLAN_SNAPSHOT_MAX_AGE"))
	if err != nil || maxAge <= 0 {
		maxAge = 3 * interval
	}
	return interval, maxAge
}

// wsHealthURL derives the realtime service's HTTP /health URL from the
// public websocket URI (ws[s]://host[:port]/... -> http[s]://host[:port]/health).
func wsHealthURL(wsURI string) string {
	if wsURI == "" {
		return ""
	}
	u, err := url.Parse(wsURI)
	if err != nil || u.Host == "" {
		return ""
	}
	switch u.Scheme {
	case "wss":
		u.Scheme = "https"
	default:
		u.Scheme = "http"
	}
	u.Path = "/health"
	u.RawQuery = ""
	return u.String()
}

// advisorTier adapts the feature gate to the advisor narrator's model-tier
// lookup. A gate error is treated as "not paid": the only consequence is that
// a card's copy is rewritten by the cheaper model.
type advisorTier struct{ gate feature.FeatureGateService }

func (t advisorTier) IsPaid(ctx context.Context, orgID uuid.UUID) bool {
	if t.gate == nil {
		return false
	}
	paid, err := t.gate.IsPaidOrganization(ctx, orgID)
	return err == nil && paid
}

// advisorMembers resolves the autopilot actor's permissions. An error here
// means the member is gone or was never in this org, and autopilot fails closed
// on it rather than falling back to acting with no permission mask at all.
type advisorMembers struct {
	orgs organization.OrganizationService
}

func (m advisorMembers) MemberPermissions(ctx context.Context, orgID, userID uuid.UUID) (models.OrganizationPermission, error) {
	if m.orgs == nil {
		return 0, errors.New("organization service unavailable")
	}
	member, xerr := m.orgs.GetMembership(ctx, orgID, userID)
	if xerr != nil {
		return 0, xerr
	}
	if member == nil || member.AcceptedAt == nil || member.IsRestricted() {
		return 0, errors.New("not a workspace-wide member of this organization")
	}
	if member.IsOwner() {
		return models.AllPermissions, nil
	}
	return member.Permissions, nil
}

// bootstrapInstanceSettings applies WARMBLY_SETTINGS_BOOTSTRAP once, on an
// instance whose settings document has never been written. It is how an
// unattended install ships its data-control answers (what is imported, what is
// kept and for how long) with the rest of the environment, so the wizard's
// choices are in place before the first mailbox is connected instead of being
// something the operator has to redo in the panel.
//
// The body is the same partial document PUT /admin/instance/settings takes.
// From the first write onwards the panel is authoritative and this is a no-op,
// so the variable can stay in .env without ever undoing a later edit.
func bootstrapInstanceSettings(ctx context.Context, svc instancesettings.Service) {
	raw := strings.TrimSpace(os.Getenv("WARMBLY_SETTINGS_BOOTSTRAP"))
	if raw == "" || svc == nil {
		return
	}
	var patch instancesettings.Patch
	if err := json.Unmarshal([]byte(raw), &patch); err != nil {
		log.Printf("WARMBLY_SETTINGS_BOOTSTRAP is not valid JSON and was ignored: %v", err)
		return
	}
	applied, err := svc.Bootstrap(ctx, patch)
	if err != nil {
		log.Printf("WARMBLY_SETTINGS_BOOTSTRAP could not be applied: %v", err)
		return
	}
	if applied {
		log.Printf("instance settings seeded from WARMBLY_SETTINGS_BOOTSTRAP")
	}
}

// typeSafeAsker turns a possibly-nil client into a possibly-nil interface, so
// a handler's nil check means "not configured" rather than "a typed nil".
func typeSafeAsker(c *typesafe.Client) typesafe.Asker {
	if c == nil {
		return nil
	}
	return c
}

// dangerZoneBilling is the provider account deletion asks about owned
// subscriptions, or nil when billing is off and the local record is the answer.
func dangerZoneBilling(svc stripe.StripeService) dangerzone.BillingLookup {
	if config.BillingProvider() != "stripe" {
		return nil
	}
	return svc
}

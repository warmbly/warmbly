package wmail

import (
	"context"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/client/goog"
	"github.com/warmbly/warmbly/internal/client/msgraph"
	"github.com/warmbly/warmbly/internal/client/smtpimap/imap"
	"github.com/warmbly/warmbly/internal/client/smtpimap/smtp"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/infrastructure/storage"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
	"golang.org/x/oauth2"
)

type GoogleService struct {
	Token    *oauth2.Token
	svc      *goog.Client
	OnUpdate func(token *oauth2.Token)
}

type OutlookService struct {
	Token    *oauth2.Token
	OnUpdate func(token *oauth2.Token)
}

type GoogleData struct {
	Client        *goog.Client
	LastHistoryID uint64
	// IMAP carries warmup engagement; nil runs it through the Gmail API.
	IMAP *GmailIMAP
	// SMTP submits warmup with full mail access; nil sends everything through the Gmail API.
	SMTP *GmailSMTP
}

type GraphData struct {
	Client *msgraph.Client
}

type SmtpImapData struct {
	ImapClient ImapConn
	SmtpClient *smtp.Client
	Mailboxes  []*models.Mailbox
	// mailbox is the UIDVALIDITY of the folder currently being walked: the
	// generation the UIDs stamped on stored messages belong to, not the
	// folder's identity.
	mailbox uint32
	// folderPath is that folder's name, which IS its identity, and folder the
	// canonical folder it maps to. Both are set alongside mailbox and stamped
	// on every stored or updated message.
	folderPath string
	folder     string
	// overflowReported keeps the "more folders than we follow" warning to
	// one per worker session; the condition is static until the user
	// reorganizes their mail.
	overflowReported bool
}

type WMail struct {
	TransportGeneration uuid.UUID
	lifecycleMu         sync.Mutex
	stopped             bool
	stopDone            chan struct{}
	active              sync.WaitGroup
	syncMu              sync.Mutex
	executionKeys       map[[32]byte]struct{}
	initialExecutionKey [32]byte
	executionData       *models.AddWorkerEmail
	grant               grantState
	diagnosticRetries   map[uuid.UUID]diagnosticRetry
	ExecutorID          uuid.UUID
	UserID              uuid.UUID
	ID                  uuid.UUID
	// OrgID scopes the organization-wide sync budget; nil for a legacy
	// personal mailbox.
	OrgID *uuid.UUID

	// OnComplaint counts an admitted recipient complaint report in the worker's health sample; nil counts nothing.
	OnComplaint func()

	Email          string
	FirstName      string
	LastName       string
	SignaturePlain string
	SignatureHTML  string

	// SaveToSent files a copy of every outbound message in the mailbox's Sent
	// folder. SMTP/IMAP only: Gmail and Graph file their own copy, so acting on
	// it there would duplicate every sent message.
	SaveToSent bool

	EmailType models.InboxProvider

	GoogleData   *GoogleData
	GraphData    *GraphData
	SmtpImapData *SmtpImapData

	Cache                     *cache.Cache
	Storage                   storage.Store
	usePostgresBodies         func() bool
	EmailMessageMapRepository repository.EmailMessageMapRepository
	SyncContext               repository.SyncContextRepository
	CipherService             cipher.CipherService

	// Sync fair use: the budget engine and the relayed state (governor.go,
	// sync_state.go). Built in NewWMail from the ADD_EMAIL payload.
	gov     syncBudget
	tracker *syncTracker
	// laneCache remembers deferred messages' lanes across passes; googleTick
	// and graphTick carry the running pass's stats into provider callbacks.
	laneCache  laneCache
	relayCache relayCache
	googleTick *tickStats
	graphTick  *tickStats
	// mapPage is the running page's batched message-map answers.
	mapPage mapPage
	// narrowDeferred is set by a narrow check that met work only the full pass does.
	narrowDeferred bool
	// googleReconciledAt is when the Gmail folder reconciliation last ran;
	// googleInboxChecked is when it last looked up an id and found it still
	// in the inbox (or gone), so the next passes spend lookups elsewhere.
	googleReconciledAt time.Time
	googleInboxChecked map[string]time.Time
	// googleFolders is the folder last reported per Gmail id this tick, so a
	// move that both adds and removes labels is reported once.
	googleFolders map[string]string
	// flagScan is the previous flag snapshot per folder name, used only on
	// IMAP servers without CONDSTORE, which cannot say what changed.
	flagScan map[string]*folderFlagScan
	// skipChecked remembers, for this session, the stored rows that left a
	// synced folder and were looked for in the skipped folders without being
	// found, so they are not searched for again on every pass.
	skipChecked map[string]struct{}
	// listed is the previous listing's count and UIDNEXT per folder name:
	// session-local, since the stored cursor advances to the SELECT view.
	listed map[string]imapListed
	// skipPending marks folders whose skipped-folder reconciliation hit the
	// per-pass search cap, so the next pass continues it.
	skipPending map[string]bool
	// drafts is, per Drafts folder name, what decides whether a pass reconciles its rows.
	drafts map[string]*imapDraftRows
	// examined holds the CONDSTORE folders this session has selected, true where the SELECT answered NOMODSEQ.
	examined map[string]bool
	// unmapPending holds map entries for unpublished arrivals whose removal
	// failed, keyed by map key; every pass retries them before it looks.
	unmapPending map[string]uuid.UUID
	// transportFailures counts consecutive passes that could not reach the
	// mail server, which paces the retry and keeps one outage to one warning.
	transportFailures int
	syncStartupError  *errx.MailError

	// wake runs the next sync pass early; push is the provider channel that fills it.
	wake chan struct{}
	// signal is poked when the mailbox's change signal (IDLE or a push channel) may have come or gone.
	signal chan struct{}
	push   pushChannel

	Ctx           context.Context
	Cancel        context.CancelFunc
	TerminateFunc func()

	onEvent func(jobType models.JobEventType, body any) error
}

func NewWMail(
	data *models.AddWorkerEmail,
	OnEvent func(eventType models.JobEventType, key string, body any) error,
	terminate func(),
	cache *cache.Cache, storage storage.Store,
	emailMessageMapRepository repository.EmailMessageMapRepository,
	syncContext repository.SyncContextRepository,
	cipherService cipher.CipherService,
) (*WMail, *errx.MailError) {
	// Use background context so the WMail outlives the AddEmail request handler.
	mailCtx, cancel := context.WithCancel(context.Background())

	mail := &WMail{
		ID:                  data.ID,
		UserID:              data.UserID,
		TransportGeneration: data.TransportGeneration,
		OrgID:               data.OrganizationID,
		Email:               data.Email,
		FirstName:           data.FirstName,
		LastName:            data.LastName,
		EmailType:           data.Type,
		// Unset in the payload means yes; see AddWorkerEmail.SavesSentCopy.
		SaveToSent: data.Type == models.InboxProviderSMTPIMAP && data.SavesSentCopy(),
		onEvent: func(jobType models.JobEventType, body any) error {
			return OnEvent(jobType, data.ID.String(), body)
		},

		Ctx:           mailCtx,
		Cancel:        cancel,
		TerminateFunc: terminate,
		wake:          make(chan struct{}, 1),
		signal:        make(chan struct{}, 1),

		Cache:                     cache,
		Storage:                   storage,
		usePostgresBodies:         config.PostgresMessageBodies,
		EmailMessageMapRepository: emailMessageMapRepository,
		SyncContext:               syncContext,
		CipherService:             cipherService,
	}
	if emailMessageMapRepository != nil && (data.Type == models.InboxProviderGoogle || data.Type == models.InboxProviderOutlook) {
		mail.EmailMessageMapRepository = newCachedMessageMap(emailMessageMapRepository)
	}
	mail.rememberExecution(data)
	mail.ApplyPush(data.Push)
	ready := false
	defer func() {
		if !ready {
			mail.Discard()
		}
	}()

	// A publisher older than the sync policy sends no Sync block; compiled
	// defaults then apply and the mailbox starts its backfill from scratch.
	var seed *models.SyncState
	var policy models.SyncPolicy
	if data.Sync != nil {
		policy = data.Sync.Policy
		seed = data.Sync.State
	}
	// A nil *cache.Cache must not become a non-nil interface holding nil.
	var gcache redisCmdable
	if cache != nil {
		gcache = cache
	}
	mail.gov = newGovernor(data.ID, data.OrganizationID, gcache, policy)
	mail.tracker = newSyncTracker(seed, func(st models.SyncState) error {
		return mail.onEvent(models.JobEventTypeSyncState, &models.JobEventSyncState{
			ReportGeneration: mail.TransportGeneration,
			UserID:           mail.UserID,
			EmailID:          mail.ID,
			State:            st,
		})
	})
	mail.tracker.transportGeneration = mail.TransportGeneration

	switch data.Type {
	case models.InboxProviderGoogle:
		if data.Google == nil {
			return nil, errx.MError(
				errx.MailErrorCritical,
				errx.MailErrorCodeAuthenticationFailed,
				"missing Google credentials in add-email payload",
				errx.MailErrorResolveMethodReload,
			)
		}
		mail.GoogleData = &GoogleData{
			Client: &goog.Client{
				Email:     data.Email,
				FirstName: data.FirstName,
				LastName:  data.LastName,

				Cache:           mail.Cache,
				OnMessageAdded:  mail.onGoogleMessageAdded,
				OnMessageRemove: mail.onGoogleMessageRemove,
				OnLabelAdd:      mail.onGoogleMessageLabelsAdded,
				OnLabelRemove:   mail.onGoogleMessageLabelsRemoved,
				// Without this a refreshed Gmail token is never persisted, so
				// the mailbox stops working roughly an hour after connect.
				OnTokenRefresh: func(_ context.Context, t *oauth2.Token) error {
					return mail.onTokenUpdate(t)
				},
			},
			LastHistoryID: data.Google.LastHistoryID,
		}

		if data.TokenSource != nil {
			// Brokered: the cloud refreshes; there is nothing to persist here.
			mail.GoogleData.Client.OnTokenRefresh = nil
			if err := mail.GoogleData.Client.InitWithSource(mailCtx, data.TokenSource); err != nil {
				return nil, err
			}
		} else if err := mail.GoogleData.Client.Init(mailCtx, data.Google.Token, data.Cfg); err != nil {
			return nil, err
		}
		imapTokens := mail.GoogleData.Client.TokenSource()
		if data.IMAPTokenSource != nil {
			imapTokens = data.IMAPTokenSource
		}
		mail.GoogleData.IMAP = NewGmailIMAP(mailCtx, data.Email, imapTokens)
		mail.GoogleData.SMTP = NewGmailSMTP(data.Email, data.FirstName, data.LastName, imapTokens)
		// The control plane knows the stored consent lacks full mail access, so IMAP is not even tried.
		if f := data.Google.FullMailAccess; f != nil && !*f {
			mail.GoogleData.IMAP.RefuseStanding(ErrGmailIMAPScope.Error())
		}
	case models.InboxProviderOutlook:
		// Microsoft/Outlook mailboxes run entirely on Microsoft Graph: RAW MIME
		// sendMail plus delta-based inbound sync. There is no IMAP/SMTP path.
		if data.Graph == nil {
			return nil, errx.MError(
				errx.MailErrorCritical,
				errx.MailErrorCodeAuthenticationFailed,
				"missing Microsoft Graph credentials in add-email payload",
				errx.MailErrorResolveMethodReload,
			)
		}
		token := data.Graph.Token
		deltaLinks := data.Graph.DeltaLinks

		mail.GraphData = &GraphData{
			Client: &msgraph.Client{
				Email:     data.Email,
				FirstName: data.FirstName,
				LastName:  data.LastName,

				User:         data.Graph.User,
				Cache:        mail.Cache,
				DeltaLinks:   cloneStringMap(deltaLinks),
				ImmutableIDs: mail.SyncContext != nil,

				OnMessageSeen:   mail.onGraphMessageSeen,
				OnMessageRemove: mail.onGraphMessageRemove,
				OnDelta:         mail.onGraphDelta,
				OnTokenRefresh: func(_ context.Context, t *oauth2.Token) error {
					return mail.onTokenUpdate(t)
				},
			},
		}

		if data.TokenSource != nil {
			mail.GraphData.Client.OnTokenRefresh = nil
			if err := mail.GraphData.Client.InitWithSource(mailCtx, data.TokenSource); err != nil {
				return nil, err
			}
		} else if err := mail.GraphData.Client.Init(mailCtx, token, data.Cfg); err != nil {
			return nil, err
		}
	case models.InboxProviderSMTPIMAP:
		// Generic SMTP/IMAP with plain-auth credentials (arbitrary providers).
		if data.SmtpImap == nil || data.SmtpImap.Credentials == nil {
			return nil, errx.MError(
				errx.MailErrorCritical,
				errx.MailErrorCodeInvalidCredentials,
				"missing SMTP/IMAP credentials in add-email payload",
				errx.MailErrorResolveMethodReload,
			)
		}
		mail.SmtpImapData = &SmtpImapData{}

		if data.ImapSync {
			conn := &imap.Client{
				Context:     mailCtx,
				Email:       data.Email,
				AuthType:    models.AuthPlain,
				Credentials: data.SmtpImap.Credentials.IMAP,

				RecheckRefusedSignIn: true,
			}
			mail.SmtpImapData.ImapClient = conn
			mail.push.imapCred = data.SmtpImap.Credentials.IMAP
			if err := conn.Connect(); err != nil {
				if !isTransportError(err) && err.Code != errx.MailErrorCodeSendingTooFast {
					return nil, err
				}
				// SMTP stays usable while the sync loop retries a temporary IMAP failure.
				mail.syncStartupError = err
			}
		}
		// Keep saved cursors even while IMAP sync is temporarily disabled.
		for i := range data.SmtpImap.Mailboxes {
			box := data.SmtpImap.Mailboxes[i]
			mail.SmtpImapData.Mailboxes = append(mail.SmtpImapData.Mailboxes, &box)
		}

		mail.SmtpImapData.SmtpClient = &smtp.Client{
			FirstName:   data.FirstName,
			LastName:    data.LastName,
			Email:       data.Email,
			AuthType:    models.AuthPlain,
			Credentials: data.SmtpImap.Credentials.SMTP,

			RecheckRefusedSignIn: true,
		}
	default:
		return nil, errx.MError(
			errx.MailErrorCritical,
			errx.MailErrorCodeUnsupported,
			"Unsupported email provider",
			errx.MailErrorResolveMethodReload,
		)
	}

	ready = true
	return mail, nil
}

// ApplySyncPolicy takes the budget from a republished ADD_EMAIL for a mailbox
// that is already loaded, so an operator's settings change lands within the
// reconciler's republish interval instead of at the next worker restart. The
// backfill window already fixed by a running import is deliberately not moved.
func (w *WMail) ApplySyncPolicy(data *models.AddWorkerEmailSyncData) {
	if data == nil || w.gov == nil {
		return
	}
	w.gov.SetPolicy(data.Policy)
}

// Discard releases a WMail that was built but never put to work.
func (w *WMail) Discard() {
	w.Stop()
}

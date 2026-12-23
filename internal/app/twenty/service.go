package twenty

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/app/crm"
	"github.com/warmbly/warmbly/internal/app/crmmode"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
	"github.com/warmbly/warmbly/internal/repository"
)

const provider = models.CRMProviderTwenty

// Twenty object and relation kind identifiers used across checkpoints,
// operation ledgers, webhooks, and relation-edge storage.
const (
	kindContact     = "contact"
	kindPerson      = "person"
	kindCompany     = "company"
	kindOpportunity = "opportunity"
	kindTask        = "task"
	kindNote        = "note"
	kindTaskTarget  = "task_target"
	kindNoteTarget  = "note_target"
)

var (
	_ crm.External     = (*Service)(nil)
	_ crmmode.Provider = (*Service)(nil)
)

var (
	errTargetUnavailable = errx.NewWithIdentifier(errx.Conflict, "twenty_target_unavailable", "Verify the connected Twenty workspace before selecting it as your CRM.")
)

// Importer creates a Warmbly contact import draft from a CSV reader.
type Importer interface {
	Create(ctx context.Context, orgID, userID uuid.UUID, r io.Reader, filename string) (*models.ContactImport, *errx.Error)
}

// Suppressor checks and updates workspace suppression state.
type Suppressor interface {
	IsRecipientSuppressed(ctx context.Context, orgID uuid.UUID, email string) (*models.SuppressedRecipient, error)
	UpsertSuppressedRecipient(ctx context.Context, entry *models.SuppressedRecipient) error
}

// Contacts reads local Warmbly contacts for ContactView and LinkContact.
type Contacts interface {
	GetByIDsAndOrganization(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID) ([]models.Contact, *errx.Error)
}

// Connections reads organization-owned Twenty integration connections.
type Connections interface {
	GetConnection(context.Context, uuid.UUID, uuid.UUID) (*models.IntegrationConnection, error)
	ConnectionConfig(context.Context, uuid.UUID, uuid.UUID) (map[string]any, *models.IntegrationConnection, error)
}

type healthMarker interface {
	MarkConnectionHealth(ctx context.Context, connID uuid.UUID, status models.IntegrationStatus, health models.IntegrationHealth, detail string)
}

func markAuthError(ctx context.Context, conns Connections, connID uuid.UUID, err error) {
	if conns == nil || connID == uuid.Nil || err == nil {
		return
	}
	hm, ok := conns.(healthMarker)
	if !ok {
		return
	}
	var pe *twentyrest.Error
	if errors.As(err, &pe) && (pe.Category == twentyrest.CategoryUnauthorized || pe.Category == twentyrest.CategoryForbidden) {
		hm.MarkConnectionHealth(ctx, connID, models.IntegrationStatusReauthRequired, models.IntegrationHealthDown,
			"Twenty refused the API key or a permission is missing: reconnect required")
	}
}

func userErrorWithAuth(ctx context.Context, conns Connections, connID *uuid.UUID, err error) *errx.Error {
	if connID != nil && *connID != uuid.Nil {
		markAuthError(ctx, conns, *connID, err)
	}
	return userError(err)
}

type org struct {
	ID          uuid.UUID
	ConnID      uuid.UUID
	Origin      string
	WorkspaceID string
	Config      models.CRMProviderConfig
	Target      *models.TwentyTargetBinding
	Client      *Client
	Settings    *repository.CRMSettingsRow
}

// Deps are the Service's collaborators.
type Deps struct {
	Repo        repository.CRMProviderRepository
	CRM         repository.CRMRepository
	Connections Connections
	Contacts    Contacts
	Holds       LeadHolder
	Suppress    Suppressor
	Importer    Importer
	Realtime    Realtime
	Cache       *cache.Cache
	PublicURL   string
}

// Service is the Twenty CRM mode for every workspace on the instance.
type Service struct {
	d Deps

	puller     *Puller
	testClient *Client

	mu       sync.Mutex
	settings map[uuid.UUID]cachedSettings
	clients  map[uuid.UUID]*orgClient
}

type orgClient struct {
	*Client
	connID       uuid.UUID
	credDigest   string
	workspaceKey string
	lastUsed     time.Time
}

type cachedSettings struct {
	row *repository.CRMSettingsRow
	at  time.Time
}

const (
	settingsTTL       = 30 * time.Second
	maxCachedSettings = 1024
	maxCachedClients  = 256
	clientIdleTTL     = 15 * time.Minute
)

// New constructs the Twenty CRM service and its internal puller.
func New(d Deps) *Service {
	s := &Service{
		d:        d,
		settings: map[uuid.UUID]cachedSettings{},
		clients:  map[uuid.UUID]*orgClient{},
	}
	s.puller = &Puller{Deps: PullDeps{
		CRM:         d.Repo,
		Connections: d.Connections,
		Holds:       d.Holds,
		Suppress:    d.Suppress,
		Realtime:    d.Realtime,
		Checkpoints: d.Repo,
		Cache:       d.Cache,
		OrgClient: func(ctx context.Context, orgID, connectionID uuid.UUID, target *models.TwentyTargetBinding) (*Client, error) {
			c, xerr := s.clientWithTarget(ctx, orgID, connectionID, target)
			if xerr != nil {
				return nil, xerr
			}
			return c, nil
		},
	}}
	return s
}

func (s *Service) Name() models.CRMProvider                { return provider }
func (s *Service) Integration() models.IntegrationProvider { return models.IntegrationTwenty }

// Active reports whether the workspace runs its CRM on Twenty using an
// authoritative settings read so cross-process switches take effect
// immediately without falling back to Warmbly's native CRM (even if ConnectionID is nil).
func (s *Service) Active(ctx context.Context, orgID uuid.UUID) bool {
	active, err := s.ActiveChecked(ctx, orgID)
	return err == nil && active
}

// ActiveChecked distinguishes a confirmed non-Twenty selection from a failed
// settings read so callers never fall back to native CRM on transient DB errors.
func (s *Service) ActiveChecked(ctx context.Context, orgID uuid.UUID) (bool, error) {
	if s == nil || s.d.Repo == nil || orgID == uuid.Nil {
		return false, nil
	}
	row, err := s.d.Repo.GetSettings(ctx, orgID)
	if err != nil {
		return false, err
	}
	s.mu.Lock()
	if _, ok := s.settings[orgID]; ok {
		s.settings[orgID] = cachedSettings{row: row, at: time.Now()}
	}
	s.mu.Unlock()
	return row != nil && row.Provider == provider, nil
}

// authoritativeProviderSelected reads settings directly from the repository so
// outbox/push routing continues queuing jobs when Twenty is selected even if the
// target is temporarily blocked (to be retried after reconnect).
func (s *Service) authoritativeProviderSelected(ctx context.Context, orgID uuid.UUID) bool {
	if s == nil || s.d.Repo == nil || orgID == uuid.Nil {
		return false
	}
	row, err := s.d.Repo.GetSettings(ctx, orgID)
	if err != nil {
		log.Warn().Err(err).Str("org_id", orgID.String()).Msg("twenty: settings lookup failed in outbox routing")
		return false
	}
	s.mu.Lock()
	if _, ok := s.settings[orgID]; ok {
		s.settings[orgID] = cachedSettings{row: row, at: time.Now()}
	}
	s.mu.Unlock()
	return row != nil && row.Provider == provider && row.ConnectionID != nil
}

// Forget drops this process's cached view of the workspace's mode and client.
func (s *Service) Forget(orgID uuid.UUID) {
	if s == nil {
		return
	}
	s.mu.Lock()
	delete(s.settings, orgID)
	delete(s.clients, orgID)
	s.mu.Unlock()
}

// PeoplePusher returns the narrow integration boundary for explicit People writes.
func (s *Service) PeoplePusher() PeoplePusher {
	return PeoplePusher{
		Repo:        s.d.Repo,
		Connections: s.d.Connections,
		Cache:       s.d.Cache,
		ClientFactory: func(ctx context.Context, orgID, connID uuid.UUID) (*Client, error) {
			client, xerr := s.client(ctx, orgID, connID)
			if xerr != nil {
				return nil, xerr
			}
			return client, nil
		},
		ClientFactoryTarget: func(ctx context.Context, orgID, connID uuid.UUID, target *models.TwentyTargetBinding) (*Client, error) {
			client, xerr := s.clientWithTarget(ctx, orgID, connID, target)
			if xerr != nil {
				return nil, xerr
			}
			return client, nil
		},
	}
}

func (s *Service) notify(ctx context.Context, orgID uuid.UUID, contactID string, objects ...string) {
	if s != nil && s.d.Realtime != nil {
		s.d.Realtime.PublishCRMSynced(ctx, orgID, objects, contactID)
	}
}

func (s *Service) targetOrigin(ctx context.Context, orgID uuid.UUID) string {
	if s == nil || s.d.Repo == nil {
		return ""
	}
	target, err := s.d.Repo.GetTwentyTarget(ctx, orgID)
	if err != nil || target == nil {
		return ""
	}
	return strings.TrimRight(strings.TrimSpace(target.Origin), "/")
}

// RunPuller runs the Twenty periodic pull loop.
func (s *Service) RunPuller(ctx context.Context) {
	if s != nil && s.puller != nil {
		s.puller.RunPuller(ctx)
	}
}

func (s *Service) settingsRow(ctx context.Context, orgID uuid.UUID) (*repository.CRMSettingsRow, error) {
	s.mu.Lock()
	if c, ok := s.settings[orgID]; ok && time.Since(c.at) < settingsTTL {
		s.mu.Unlock()
		return c.row, nil
	}
	s.mu.Unlock()
	row, err := s.d.Repo.GetSettings(ctx, orgID)
	if err != nil {
		return nil, err
	}
	s.mu.Lock()
	if _, exists := s.settings[orgID]; !exists && len(s.settings) >= maxCachedSettings {
		now := time.Now()
		for id, c := range s.settings {
			if now.Sub(c.at) >= settingsTTL {
				delete(s.settings, id)
			}
		}
		if len(s.settings) >= maxCachedSettings {
			for id := range s.settings {
				delete(s.settings, id)
				break
			}
		}
	}
	s.settings[orgID] = cachedSettings{row: row, at: time.Now()}
	s.mu.Unlock()
	return row, nil
}

func credentialDigest(origin, apiKey string) string {
	sum := sha256.Sum256([]byte(origin + "\x00" + apiKey))
	return hex.EncodeToString(sum[:])
}

func workspaceBudgetKey(target *models.TwentyTargetBinding, connID uuid.UUID) string {
	if target != nil {
		if ws := strings.TrimSpace(target.WorkspaceID); ws != "" {
			return ws
		}
	}
	return connID.String()
}

func (s *Service) client(ctx context.Context, orgID, connectionID uuid.UUID) (*Client, *errx.Error) {
	var target *models.TwentyTargetBinding
	if s.d.Repo != nil {
		target, _ = s.d.Repo.GetTwentyTarget(ctx, orgID)
	}
	return s.clientWithTarget(ctx, orgID, connectionID, target)
}

func (s *Service) clientWithTarget(ctx context.Context, orgID, connectionID uuid.UUID, target *models.TwentyTargetBinding) (*Client, *errx.Error) {
	if s != nil && s.testClient != nil {
		return s.testClient, nil
	}
	if s.d.Connections == nil || connectionID == uuid.Nil {
		return nil, errTargetUnavailable
	}
	config, conn, err := s.d.Connections.ConnectionConfig(ctx, orgID, connectionID)
	if err != nil || conn == nil || conn.OrganizationID != orgID || conn.Provider != models.IntegrationTwenty {
		return nil, errTargetUnavailable
	}
	origin, _ := config["origin"].(string)
	apiKey, _ := config["api_key"].(string)
	digest := credentialDigest(origin, apiKey)

	wsKey := workspaceBudgetKey(target, connectionID)

	now := time.Now()
	s.mu.Lock()
	if oc, ok := s.clients[orgID]; ok && oc.connID == connectionID && oc.credDigest == digest && oc.workspaceKey == wsKey && oc.Client != nil {
		oc.lastUsed = now
		s.mu.Unlock()
		return oc.Client, nil
	}
	s.mu.Unlock()

	client, err := NewClientForWorkspace(origin, apiKey, wsKey, s.d.Cache)
	if err != nil {
		return nil, errx.NewPublic(errx.BadRequest, "The Twenty connection details are invalid.")
	}
	s.mu.Lock()
	for id, oc := range s.clients {
		if now.Sub(oc.lastUsed) >= clientIdleTTL {
			delete(s.clients, id)
		}
	}
	if _, exists := s.clients[orgID]; !exists && len(s.clients) >= maxCachedClients {
		var oldestID uuid.UUID
		var oldestAt time.Time
		for id, oc := range s.clients {
			if oldestID == uuid.Nil || oc.lastUsed.Before(oldestAt) {
				oldestID = id
				oldestAt = oc.lastUsed
			}
		}
		if oldestID != uuid.Nil {
			delete(s.clients, oldestID)
		}
	}
	s.clients[orgID] = &orgClient{Client: client, connID: connectionID, credDigest: digest, workspaceKey: wsKey, lastUsed: now}
	s.mu.Unlock()
	return client, nil
}

func (s *Service) resolve(ctx context.Context, orgID uuid.UUID) (*org, error) {
	if s == nil || s.d.Repo == nil || orgID == uuid.Nil {
		return nil, errx.NewWithIdentifier(errx.Conflict, "crm_not_connected", "Twenty is not connected.")
	}
	row, err := s.settingsRow(ctx, orgID)
	if err != nil {
		return nil, err
	}
	if row == nil || row.Provider != provider || row.ConnectionID == nil {
		return nil, errx.NewWithIdentifier(errx.Conflict, "crm_not_connected", "Twenty is not connected.")
	}
	target, err := s.d.Repo.GetTwentyTarget(ctx, orgID)
	if err != nil {
		return nil, err
	}
	if target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != *row.ConnectionID {
		return nil, errTargetUnavailable
	}
	client, xerr := s.clientWithTarget(ctx, orgID, *row.ConnectionID, target)
	if xerr != nil {
		return nil, xerr
	}
	return &org{
		ID:          orgID,
		ConnID:      *row.ConnectionID,
		Origin:      strings.TrimRight(strings.TrimSpace(target.Origin), "/"),
		WorkspaceID: target.WorkspaceID,
		Config:      row.Config,
		Target:      target,
		Client:      client,
		Settings:    row,
	}, nil
}

func (s *Service) mustResolve(ctx context.Context, orgID uuid.UUID) (*org, *errx.Error) {
	o, err := s.resolve(ctx, orgID)
	if err == nil {
		return o, nil
	}
	var xe *errx.Error
	if errors.As(err, &xe) {
		return nil, xe
	}
	return nil, errx.InternalError()
}

func (s *Service) selectedClient(ctx context.Context, orgID uuid.UUID) (*Client, *models.TwentyTargetBinding, *errx.Error) {
	o, xerr := s.mustResolve(ctx, orgID)
	if xerr != nil {
		return nil, nil, xerr
	}
	return o.Client, o.Target, nil
}

func (s *Service) claim(ctx context.Context, key string, ttl time.Duration) bool {
	if s == nil || s.d.Cache == nil {
		return true
	}
	ok, err := s.d.Cache.SetNX(ctx, "twenty:lock:"+key, "1", ttl).Result()
	return err == nil && ok
}

func (s *Service) release(ctx context.Context, key string) {
	if s == nil || s.d.Cache == nil {
		return
	}
	_ = s.d.Cache.Del(ctx, "twenty:lock:"+key).Err()
}

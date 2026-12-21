package twenty

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/crm"
	"github.com/warmbly/warmbly/internal/app/crmmode"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/cache"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
	"github.com/warmbly/warmbly/internal/repository"
)

const provider = models.CRMProviderTwenty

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

// Suppressor checks workspace suppression state before importing.
type Suppressor interface {
	IsRecipientSuppressed(ctx context.Context, orgID uuid.UUID, email string) (*models.SuppressedRecipient, error)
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

// Deps are the Service's collaborators.
type Deps struct {
	Repo          repository.CRMProviderRepository
	CRM           repository.CRMRepository
	Connections   Connections
	Contacts      Contacts
	Holds         LeadHolder
	Suppress      Suppressor
	Importer      Importer
	Realtime      Realtime
	Cache         *cache.Cache
	PublicURL     string
	WebhookSecret string
}

// Service is the Twenty CRM mode for every workspace on the instance.
type Service struct {
	d Deps

	*CRMExternal
	puller  *Puller
	drainer *Drainer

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

// New constructs the Twenty CRM service and its internal puller, drainer, and
// write-through external adapter.
func New(d Deps) *Service {
	ext := NewCRMExternalWithCache(d.Repo, d.Connections, d.Cache)
	ext.realtime = d.Realtime
	s := &Service{
		d:           d,
		CRMExternal: ext,
		settings:    map[uuid.UUID]cachedSettings{},
		clients:     map[uuid.UUID]*orgClient{},
	}
	s.puller = &Puller{Deps: PullDeps{
		CRM:         d.Repo,
		Connections: d.Connections,
		Holds:       d.Holds,
		Suppress:    d.Suppress,
		Realtime:    d.Realtime,
		Checkpoints: d.Repo,
		Cache:       d.Cache,
	}}
	s.drainer = &Drainer{
		Repo:        d.Repo,
		CRM:         d.CRM,
		Contacts:    d.Contacts,
		Connections: d.Connections,
		Holds:       d.Holds,
		Realtime:    d.Realtime,
		Cache:       d.Cache,
		ClientFactory: func(ctx context.Context, orgID, connID uuid.UUID) (*Client, error) {
			client, xerr := s.client(ctx, orgID, connID)
			if xerr != nil {
				return nil, xerr
			}
			return client, nil
		},
	}
	return s
}

func (s *Service) Name() models.CRMProvider                { return provider }
func (s *Service) Integration() models.IntegrationProvider { return models.IntegrationTwenty }

// Active reports whether the workspace runs its CRM on Twenty using an
// authoritative settings read so cross-process switches take effect
// immediately without falling back to Warmbly's native CRM.
func (s *Service) Active(ctx context.Context, orgID uuid.UUID) bool {
	if s == nil || s.d.Repo == nil || orgID == uuid.Nil {
		return false
	}
	row, err := s.d.Repo.GetSettings(ctx, orgID)
	if err != nil {
		return false
	}
	s.mu.Lock()
	if _, ok := s.settings[orgID]; ok {
		s.settings[orgID] = cachedSettings{row: row, at: time.Now()}
	}
	s.mu.Unlock()
	return row != nil && row.Provider == provider
}

// activeAuthoritative reads settings and target readiness directly from the
// repository so cross-process outbox routing never drops events on a stale
// cache without growing s.settings for unrelated workspaces.
func (s *Service) activeAuthoritative(ctx context.Context, orgID uuid.UUID) bool {
	if s == nil || s.d.Repo == nil || orgID == uuid.Nil {
		return false
	}
	row, err := s.d.Repo.GetSettings(ctx, orgID)
	if err != nil {
		return false
	}
	s.mu.Lock()
	if _, ok := s.settings[orgID]; ok {
		s.settings[orgID] = cachedSettings{row: row, at: time.Now()}
	}
	s.mu.Unlock()
	if row == nil || row.Provider != provider || row.ConnectionID == nil {
		return false
	}
	target, err := s.d.Repo.GetTwentyTarget(ctx, orgID)
	return err == nil && target != nil && target.State == models.TwentyTargetActive && target.ConnectionID != nil && *target.ConnectionID == *row.ConnectionID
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
	return PeoplePusher{Repo: s.d.Repo, Connections: s.d.Connections, Cache: s.d.Cache}
}

// RunDrainer runs the Twenty outbox drainer loop.
func (s *Service) RunDrainer(ctx context.Context) {
	if s != nil && s.drainer != nil {
		s.drainer.RunDrainer(ctx)
	}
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

func (s *Service) selectedClient(ctx context.Context, orgID uuid.UUID) (*Client, *models.TwentyTargetBinding, *errx.Error) {
	row, err := s.settingsRow(ctx, orgID)
	if err != nil || row == nil || row.Provider != provider || row.ConnectionID == nil {
		return nil, nil, errTargetUnavailable
	}
	target, err := s.d.Repo.GetTwentyTarget(ctx, orgID)
	if err != nil || target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != *row.ConnectionID {
		return nil, nil, errTargetUnavailable
	}
	client, xerr := s.clientWithTarget(ctx, orgID, *row.ConnectionID, target)
	if xerr != nil {
		return nil, nil, xerr
	}
	return client, target, nil
}

var (
	ErrScopeRequired = errors.New("twenty organization and target are required")
	ErrContactEmail  = errors.New("a valid primary contact email is required")
)

// ContactProjection is the only local data shape accepted by the standalone
// People service. Omitted fields are not sent to Twenty.
type ContactProjection struct {
	LocalID             uuid.UUID
	PrimaryEmail        string
	AdditionalEmails    []string
	AdditionalEmailsSet bool
	FirstName           *string
	LastName            *string
	Phone               *string
	JobTitle            *string
	CompanyID           *uuid.UUID
	LinkedInURL         *string
	CustomFields        map[string]any
}

// PeopleMutationResult reports a verified no-op, update, or create.
type PeopleMutationResult struct {
	LocalID  uuid.UUID
	RemoteID uuid.UUID
	Action   string
	Changed  bool
}

// PeopleClient is the narrow provider surface needed by this service.
type PeopleClient interface {
	FindPersonByPrimaryEmail(context.Context, string) (*Person, error)
	GetPerson(context.Context, uuid.UUID) (Person, error)
	UpdatePerson(context.Context, uuid.UUID, PersonUpdate) (Person, error)
	CreatePerson(context.Context, PersonCreate) (Person, error)
}

// PeopleLinkStore is an optional link resolver so UpsertPerson checks existing
// links before issuing a directory lookup.
type PeopleLinkStore interface {
	GetLinkByLocal(context.Context, uuid.UUID, models.CRMProvider, string, uuid.UUID) (*models.CRMExternalLink, error)
	UpsertLink(context.Context, *models.CRMExternalLink) error
}

// PeopleService is deliberately independent from the integration package. Both
// manual and event-driven callers use this same scoped operation boundary.
type PeopleService struct {
	Operations OperationStore
	Links      PeopleLinkStore
}

// UpsertPerson reconciles one contact against one verified target. It resolves
// existing links and pending operations first, updates only changed mapped
// fields on a verified active match, and never retries an ambiguous create as a
// second create.
func (s *PeopleService) UpsertPerson(ctx context.Context, orgID uuid.UUID, target *models.TwentyTargetBinding, client PeopleClient, contact ContactProjection, configurationRevision int64) (PeopleMutationResult, error) {
	if orgID == uuid.Nil || target == nil || target.OrganizationID != orgID || target.Generation <= 0 ||
		target.State != models.TwentyTargetActive || client == nil || s == nil || s.Operations == nil {
		return PeopleMutationResult{}, ErrScopeRequired
	}
	wantEmail := NormalizeEmail(contact.PrimaryEmail)
	if contact.LocalID == uuid.Nil || wantEmail == "" || !strings.Contains(wantEmail, "@") {
		return PeopleMutationResult{}, ErrContactEmail
	}
	if configurationRevision <= 0 {
		configurationRevision = 1
	}

	// 1. Check existing link before scanning or creating.
	var remote *Person
	if s.Links != nil {
		link, lerr := s.Links.GetLinkByLocal(ctx, orgID, models.CRMProviderTwenty, "contact", contact.LocalID)
		if lerr != nil {
			return PeopleMutationResult{}, lerr
		}
		if link != nil && link.ExternalID != "" {
			linkedID, perr := uuid.Parse(link.ExternalID)
			if perr != nil || linkedID == uuid.Nil {
				return PeopleMutationResult{}, ErrOperationNeedsReview
			}
			fetched, gerr := client.GetPerson(ctx, linkedID)
			if gerr != nil {
				return PeopleMutationResult{}, gerr
			}
			if fetched.DeletedAt != nil {
				return PeopleMutationResult{}, fmt.Errorf("%w: linked person is archived", ErrOperationNeedsReview)
			}
			if NormalizeEmail(fetched.Emails.PrimaryEmail) != "" && NormalizeEmail(fetched.Emails.PrimaryEmail) != wantEmail {
				return PeopleMutationResult{}, fmt.Errorf("%w: linked person email differs from local contact", ErrOperationNeedsReview)
			}
			remote = &fetched
		}
	}

	// 2. If unlinked, perform GET-first exact primary-email lookup.
	if remote == nil {
		found, err := client.FindPersonByPrimaryEmail(ctx, wantEmail)
		if err != nil {
			return PeopleMutationResult{}, err
		}
		if found != nil {
			if found.DeletedAt != nil {
				return PeopleMutationResult{}, fmt.Errorf("%w: matched person is archived", ErrOperationNeedsReview)
			}
			remote = found
		}
	}

	if remote != nil {
		patch := personPatch(contact, *remote)
		if patch == nil {
			if err := s.saveLink(ctx, orgID, contact.LocalID, remote.ID); err != nil {
				return PeopleMutationResult{}, err
			}
			return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: remote.ID, Action: "confirmed", Changed: false}, nil
		}
		updated, err := client.UpdatePerson(ctx, remote.ID, *patch)
		if err != nil {
			return PeopleMutationResult{}, err
		}
		if err := s.saveLink(ctx, orgID, contact.LocalID, updated.ID); err != nil {
			return PeopleMutationResult{}, err
		}
		return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: updated.ID, Action: "updated", Changed: true}, nil
	}

	// 3. Confirmed absence: consult/prepare durable operation ledger.
	engine := &OperationEngine{Store: s.Operations}
	op, err := s.Operations.PrepareTwentyOperation(ctx, orgID, target.Generation, configurationRevision, "person", contact.LocalID)
	if err != nil {
		return PeopleMutationResult{}, err
	}
	if op.State == models.TwentyOperationCompleted && op.ExternalID != nil && *op.ExternalID != uuid.Nil {
		if err := s.saveLink(ctx, orgID, contact.LocalID, *op.ExternalID); err != nil {
			return PeopleMutationResult{}, err
		}
		return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: *op.ExternalID, Action: "confirmed", Changed: false}, nil
	}
	if op.State == models.TwentyOperationDispatchedUnknown {
		res, rerr := engine.Reconcile(ctx, op, peopleOperationProvider{client: client})
		if rerr != nil {
			return PeopleMutationResult{}, rerr
		}
		if res.RemoteID != nil && *res.RemoteID != uuid.Nil {
			if err := s.saveLink(ctx, orgID, contact.LocalID, *res.RemoteID); err != nil {
				return PeopleMutationResult{}, err
			}
			return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: *res.RemoteID, Action: "confirmed", Changed: false}, nil
		}
		return PeopleMutationResult{}, ErrOperationNeedsReview
	}
	if op.State == models.TwentyOperationRemoteIdentified && op.ExternalID != nil && *op.ExternalID != uuid.Nil {
		res, ierr := engine.Identify(ctx, op, *op.ExternalID)
		if ierr != nil {
			return PeopleMutationResult{}, ierr
		}
		if err := s.saveLink(ctx, orgID, contact.LocalID, *res.RemoteID); err != nil {
			return PeopleMutationResult{}, err
		}
		return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: *res.RemoteID, Action: "confirmed", Changed: false}, nil
	}
	if op.State != models.TwentyOperationPrepared {
		return PeopleMutationResult{}, ErrOperationNeedsReview
	}

	reservedID := op.ID
	input := PersonCreate{
		ID:     &reservedID,
		Emails: PersonEmails{PrimaryEmail: wantEmail, AdditionalEmails: append([]string(nil), contact.AdditionalEmails...)},
	}
	if contact.FirstName != nil || contact.LastName != nil {
		input.Name = PersonName{FirstName: valueOrEmpty(contact.FirstName), LastName: valueOrEmpty(contact.LastName)}
	}
	if contact.Phone != nil {
		if phones, ok := parsePersonPhones(*contact.Phone); ok {
			input.Phones = &phones
		}
	}
	if contact.JobTitle != nil {
		input.JobTitle = strings.TrimSpace(*contact.JobTitle)
	}
	result, err := engine.DispatchUnknown(ctx, op, peopleOperationProvider{client: client}, input)
	if err != nil {
		return PeopleMutationResult{}, err
	}
	if result.RemoteID == nil || *result.RemoteID == uuid.Nil {
		return PeopleMutationResult{}, errors.New("Twenty create was not confirmed")
	}
	if err := s.saveLink(ctx, orgID, contact.LocalID, *result.RemoteID); err != nil {
		return PeopleMutationResult{}, err
	}
	return PeopleMutationResult{LocalID: contact.LocalID, RemoteID: *result.RemoteID, Action: "created", Changed: true}, nil
}

func (s *PeopleService) saveLink(ctx context.Context, orgID, localID, remoteID uuid.UUID) error {
	if s.Links == nil || localID == uuid.Nil || remoteID == uuid.Nil {
		return nil
	}
	return s.Links.UpsertLink(ctx, &models.CRMExternalLink{
		OrganizationID: orgID,
		Provider:       models.CRMProviderTwenty,
		ObjectType:     "contact",
		LocalID:        localID,
		ExternalID:     remoteID.String(),
	})
}

type peopleOperationProvider struct{ client PeopleClient }

func (p peopleOperationProvider) Create(ctx context.Context, _ string, input any) (uuid.UUID, error) {
	create, ok := input.(PersonCreate)
	if !ok {
		return uuid.Nil, errors.New("invalid Twenty person create input")
	}
	person, err := p.client.CreatePerson(ctx, create)
	if err != nil {
		return uuid.Nil, err
	}
	return person.ID, nil
}

func (p peopleOperationProvider) FindByOperation(ctx context.Context, objectKind string, operationID uuid.UUID) (uuid.UUID, bool, error) {
	if objectKind != "person" || operationID == uuid.Nil {
		return uuid.Nil, false, errors.New("invalid Twenty person recovery identity")
	}
	person, err := p.client.GetPerson(ctx, operationID)
	if err != nil {
		if errors.Is(err, ErrPersonNotFound) {
			return uuid.Nil, false, nil
		}
		return uuid.Nil, false, err
	}
	if person.ID != operationID {
		return uuid.Nil, false, errors.New("Twenty person recovery returned the wrong id")
	}
	return person.ID, true, nil
}

func personPatch(contact ContactProjection, remote Person) *PersonUpdate {
	patch := &PersonUpdate{}
	changed := false
	if contact.FirstName != nil && strings.TrimSpace(*contact.FirstName) != remote.Name.FirstName {
		name := remote.Name
		name.FirstName = strings.TrimSpace(*contact.FirstName)
		patch.Name = &name
		changed = true
	}
	if contact.LastName != nil && strings.TrimSpace(*contact.LastName) != remote.Name.LastName {
		name := remote.Name
		if patch.Name != nil {
			name = *patch.Name
		}
		name.LastName = strings.TrimSpace(*contact.LastName)
		patch.Name = &name
		changed = true
	}
	if contact.Phone != nil {
		if parsed, ok := parsePersonPhones(*contact.Phone); ok && !samePersonPhones(parsed, remote.Phones) {
			phones := remote.Phones
			phones.PrimaryPhoneNumber = parsed.PrimaryPhoneNumber
			phones.PrimaryPhoneCountryCode = parsed.PrimaryPhoneCountryCode
			phones.PrimaryPhoneCallingCode = parsed.PrimaryPhoneCallingCode
			patch.Phones = &phones
			changed = true
		}
	}
	if contact.JobTitle != nil && strings.TrimSpace(*contact.JobTitle) != remote.JobTitle {
		job := strings.TrimSpace(*contact.JobTitle)
		patch.JobTitle = &job
		changed = true
	}
	if contact.AdditionalEmailsSet || len(contact.AdditionalEmails) > 0 {
		wantAdd := normalizeEmailList(contact.AdditionalEmails)
		haveAdd := normalizeEmailList(remote.Emails.AdditionalEmails)
		if !stringSlicesEqual(wantAdd, haveAdd) {
			emails := remote.Emails
			emails.AdditionalEmails = wantAdd
			patch.Emails = &emails
			changed = true
		}
	}
	if !changed {
		return nil
	}
	return patch
}

func normalizeEmailList(in []string) []string {
	out := make([]string, 0, len(in))
	seen := make(map[string]struct{}, len(in))
	for _, raw := range in {
		e := NormalizeEmail(raw)
		if e == "" {
			continue
		}
		if _, ok := seen[e]; ok {
			continue
		}
		seen[e] = struct{}{}
		out = append(out, e)
	}
	return out
}

func stringSlicesEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func valueOrEmpty(value *string) string {
	if value == nil {
		return ""
	}
	return strings.TrimSpace(*value)
}

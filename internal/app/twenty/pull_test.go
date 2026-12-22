package twenty

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
)

type pullCRMRepo struct {
	repository.CRMProviderRepository
	settings *repository.CRMSettingsRow
	target   *models.TwentyTargetBinding
	ids      map[string]uuid.UUID
	upserts  []*models.CRMContactRecord
	cursors  int
}

func (r *pullCRMRepo) GetSettings(context.Context, uuid.UUID) (*repository.CRMSettingsRow, error) {
	return r.settings, nil
}
func (r *pullCRMRepo) GetTwentyTarget(context.Context, uuid.UUID) (*models.TwentyTargetBinding, error) {
	return r.target, nil
}
func (r *pullCRMRepo) ContactIDsByEmail(context.Context, uuid.UUID, []string) (map[string]uuid.UUID, error) {
	return r.ids, nil
}
func (r *pullCRMRepo) UpsertContactRecord(_ context.Context, record *models.CRMContactRecord) error {
	r.upserts = append(r.upserts, record)
	return nil
}
func (r *pullCRMRepo) SetCursor(context.Context, uuid.UUID, models.CRMProvider, string, *time.Time, string) error {
	r.cursors++
	return nil
}
func (r *pullCRMRepo) GetLinkByExternal(context.Context, uuid.UUID, models.CRMProvider, string, string) (*models.CRMExternalLink, error) {
	return nil, nil
}
func (r *pullCRMRepo) LinksForExternal(context.Context, uuid.UUID, models.CRMProvider, string, []string) (map[string]models.CRMExternalLink, error) {
	return map[string]models.CRMExternalLink{}, nil
}
func (r *pullCRMRepo) UpsertLink(context.Context, *models.CRMExternalLink) error {
	return nil
}
func (r *pullCRMRepo) GetContactRecord(context.Context, uuid.UUID, uuid.UUID, models.CRMProvider) (*models.CRMContactRecord, error) {
	return nil, nil
}
func (r *pullCRMRepo) GetContactRecordsByIDsTx(context.Context, pgx.Tx, uuid.UUID, models.CRMProvider, []uuid.UUID) (map[uuid.UUID]*models.CRMContactRecord, error) {
	return map[uuid.UUID]*models.CRMContactRecord{}, nil
}
func (r *pullCRMRepo) UpdateContactFields(context.Context, uuid.UUID, uuid.UUID, map[string]string, map[string]string) error {
	return nil
}

type pullConnection struct {
	config map[string]any
	conn   *models.IntegrationConnection
}

func (r pullConnection) GetConnection(context.Context, uuid.UUID, uuid.UUID) (*models.IntegrationConnection, error) {
	return r.conn, nil
}

func (r pullConnection) ConnectionConfig(context.Context, uuid.UUID, uuid.UUID) (map[string]any, *models.IntegrationConnection, error) {
	return r.config, r.conn, nil
}

type pullPeople struct {
	pages []PeoplePage
	calls []string
}

func (p *pullPeople) ListPeople(_ context.Context, _ int, after string) (PeoplePage, error) {
	p.calls = append(p.calls, after)
	if len(p.calls) > len(p.pages) {
		return PeoplePage{}, errors.New("unexpected page")
	}
	return p.pages[len(p.calls)-1], nil
}

func TestPullOrganizationRefusesInactiveTargetBeforeOpeningConnection(t *testing.T) {
	orgID, connID := uuid.New(), uuid.New()
	repo := &pullCRMRepo{settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID}, target: &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetBlocked, Generation: 1}}
	opened := false
	p := &Puller{Deps: PullDeps{CRM: repo, Connections: pullConnection{}, ClientFactory: func(string, string) (PeopleLister, error) { opened = true; return nil, nil }}}
	if err := p.PullOrganization(context.Background(), orgID); err == nil || opened {
		t.Fatalf("pull err=%v opened=%v, want target refusal before credentials", err, opened)
	}
}

func TestPullOrganizationMirrorsOnlyOrganizationOwnedExactEmailMatches(t *testing.T) {
	orgID, connID, contactID, remoteID := uuid.New(), uuid.New(), uuid.New(), uuid.New()
	repo := &pullCRMRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
		ids:      map[string]uuid.UUID{"ada@example.test": contactID},
	}
	people := &pullPeople{pages: []PeoplePage{{Data: struct {
		People []Person `json:"people"`
	}{People: []Person{{ID: remoteID, Emails: PersonEmails{PrimaryEmail: "Ada@Example.Test"}, Name: PersonName{FirstName: "Ada"}}}}, PageInfo: PageInfo{HasNextPage: false}}}}
	p := &Puller{Deps: PullDeps{CRM: repo, Connections: pullConnection{config: map[string]any{"origin": "https://twenty.example.test", "api_key": "secret"}, conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}}, ClientFactory: func(string, string) (PeopleLister, error) { return people, nil }}}
	if err := p.PullOrganization(context.Background(), orgID); err != nil {
		t.Fatal(err)
	}
	if len(repo.upserts) != 1 || repo.upserts[0].ContactID != contactID || repo.upserts[0].ExternalID != remoteID.String() || len(people.calls) != 1 {
		t.Fatalf("unexpected mirror: %+v calls=%v", repo.upserts, people.calls)
	}
}

func TestPullOrganizationStopsAfterBoundedPages(t *testing.T) {
	orgID, connID := uuid.New(), uuid.New()
	repo := &pullCRMRepo{settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID}, target: &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1}}
	pages := make([]PeoplePage, pullPageLimit)
	for i := range pages {
		pages[i].Data.People = []Person{{ID: uuid.New(), Emails: PersonEmails{PrimaryEmail: "a@example.test"}}}
		pages[i].PageInfo = PageInfo{HasNextPage: true, EndCursor: uuid.NewString()}
	}
	people := &pullPeople{pages: pages}
	p := &Puller{Deps: PullDeps{CRM: repo, Connections: pullConnection{config: map[string]any{"origin": "https://twenty.example.test", "api_key": "secret"}, conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}}, ClientFactory: func(string, string) (PeopleLister, error) { return people, nil }}}
	if err := p.PullOrganization(context.Background(), orgID); err == nil || len(people.calls) != pullPageLimit {
		t.Fatalf("err=%v calls=%d, want bounded pull refusal", err, len(people.calls))
	}
}

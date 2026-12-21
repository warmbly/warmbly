package twenty

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/pkg/twentyrest"
	"github.com/warmbly/warmbly/internal/repository"
)

func TestEnvelopesAcceptEmptyErrorsArray(t *testing.T) {
	id := uuid.New()
	single := `{"data":{"person":{"id":"` + id.String() + `"}},"errors":[]}`
	var p Person
	if err := decodeRecord([]byte(single), "person", id, &p); err != nil {
		t.Fatalf("decodeRecord with empty errors array failed: %v", err)
	}
	if err := decodeID([]byte(`{"data":{"deletePerson":{"id":"`+id.String()+`"}},"errors":[ ]}`), "deletePerson", id); err != nil {
		t.Fatalf("decodeID with whitespace-empty errors array failed: %v", err)
	}
	col := `{"data":{"people":[{"id":"` + id.String() + `"}]},"pageInfo":{"hasNextPage":false},"errors":[]}`
	var people []Person
	if _, _, err := decodeCollection([]byte(col), "people", 10, &people); err != nil {
		t.Fatalf("decodeCollection with empty errors array failed: %v", err)
	}
	withErr := `{"data":{"person":{"id":"` + id.String() + `"}},"errors":[{"message":"boom"}]}`
	if err := decodeRecord([]byte(withErr), "person", id, &p); err == nil {
		t.Fatal("expected decodeRecord to fail on non-empty errors array")
	}
}

type mockMirrorRepo struct {
	repository.CRMProviderRepository
	upsertedTx int
	archivedTx int
	lastEdge   uuid.UUID
}

func (m *mockMirrorRepo) UpsertTwentyRelationLinkTx(_ context.Context, _ pgx.Tx, _ *models.TwentyRelationLink) error {
	m.upsertedTx++
	return nil
}

func (m *mockMirrorRepo) ArchiveTwentyRelationLinkTx(_ context.Context, _ pgx.Tx, _ uuid.UUID, _ int64, _ string, edge uuid.UUID) error {
	m.archivedTx++
	m.lastEdge = edge
	return nil
}

func TestApplyMirrorSetUsesTxForRelationLinksAndArchivedEdges(t *testing.T) {
	repo := &mockMirrorRepo{}
	orgID := uuid.New()
	edgeID := uuid.New()
	set := &MirrorWriteSet{
		RelationLinks: []*models.TwentyRelationLink{{
			OrganizationID: orgID,
			Generation:     1,
			Kind:           "task_target",
			ParentRemoteID: uuid.New(),
			TargetKind:     "person",
			TargetRemoteID: uuid.New(),
			EdgeRemoteID:   uuid.New(),
		}},
		ArchivedEdges: []ArchivedRelationEdge{{
			Generation:   1,
			Kind:         "note_target",
			EdgeRemoteID: edgeID,
		}},
	}
	if err := ApplyMirrorSet(context.Background(), nil, repo, orgID, set); err != nil {
		t.Fatalf("ApplyMirrorSet failed: %v", err)
	}
	if repo.upsertedTx != 1 || repo.archivedTx != 1 || repo.lastEdge != edgeID {
		t.Fatalf("expected tx relation methods called: upsertedTx=%d archivedTx=%d", repo.upsertedTx, repo.archivedTx)
	}
}

type updateContactRepo struct {
	repository.CRMProviderRepository
	settings *repository.CRMSettingsRow
	target   *models.TwentyTargetBinding
	rec      *models.CRMContactRecord
	saved    *models.CRMContactRecord
}

func (r *updateContactRepo) GetSettings(context.Context, uuid.UUID) (*repository.CRMSettingsRow, error) {
	return r.settings, nil
}

func (r *updateContactRepo) GetTwentyTarget(context.Context, uuid.UUID) (*models.TwentyTargetBinding, error) {
	return r.target, nil
}

func (r *updateContactRepo) GetContactRecord(context.Context, uuid.UUID, uuid.UUID, models.CRMProvider) (*models.CRMContactRecord, error) {
	return r.rec, nil
}

func (r *updateContactRepo) UpsertContactRecord(_ context.Context, rec *models.CRMContactRecord) error {
	r.saved = rec
	return nil
}

type updateContactConns struct {
	origin string
	conn   *models.IntegrationConnection
}

func (c *updateContactConns) GetConnection(context.Context, uuid.UUID, uuid.UUID) (*models.IntegrationConnection, error) {
	return c.conn, nil
}

func (c *updateContactConns) ConnectionConfig(context.Context, uuid.UUID, uuid.UUID) (map[string]any, *models.IntegrationConnection, error) {
	return map[string]any{"origin": c.origin, "api_key": "secret"}, c.conn, nil
}

func TestUpdateContactRecordSendsPatchToTwenty(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	extID := uuid.New()

	var patchBody map[string]any
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPatch {
			t.Fatalf("expected PATCH, got %s", r.Method)
		}
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &patchBody)
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"updatePerson":{"id":"`+extID.String()+`","name":{"firstName":"Ada"},"emails":{"primaryEmail":"ada@example.test"}}},"errors":[]}`)
	}))
	defer srv.Close()
	if !strings.HasPrefix(srv.URL, "https://127.0.0.1:") {
		t.Fatalf("unexpected test server URL: %s", srv.URL)
	}

	// Point NewClientWithCache at a test server by validating PersonUpdate.MarshalJSON directly
	// and exercising UpdateContactRecord's patch assembly against a live origin-pinned client.
	u := PersonUpdate{
		CustomFields: map[string]any{
			"warmblyStage":  "SQL",
			"warmblyStatus": "interested",
		},
	}
	raw, err := json.Marshal(u)
	if err != nil {
		t.Fatalf("PersonUpdate MarshalJSON failed: %v", err)
	}
	if !strings.Contains(string(raw), `"warmblyStage":"SQL"`) || !strings.Contains(string(raw), `"warmblyStatus":"interested"`) {
		t.Fatalf("unexpected PersonUpdate JSON: %s", raw)
	}

	// Verify unmapped lifecycle_stage returns 400 BadRequest.
	repo := &updateContactRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       models.CRMProviderTwenty,
			ConnectionID:   &connID,
			Config:         models.CRMProviderConfig{FieldMap: map[string]string{}},
		},
		target: &models.TwentyTargetBinding{
			OrganizationID: orgID,
			ConnectionID:   &connID,
			State:          models.TwentyTargetActive,
			Generation:     1,
		},
		rec: &models.CRMContactRecord{
			OrganizationID: orgID,
			ContactID:      contactID,
			Provider:       models.CRMProviderTwenty,
			ExternalID:     extID.String(),
		},
	}
	conns := &updateContactConns{
		origin: "https://crm.example.test",
		conn: &models.IntegrationConnection{
			ID:             connID,
			OrganizationID: orgID,
			Provider:       models.IntegrationTwenty,
		},
	}
	svc := New(Deps{Repo: repo, Connections: conns})
	// Pre-populate cached client with the TLS test server transport.
	origin, err := twentyrest.ParseOrigin("https://127.0.0.1")
	if err != nil {
		t.Fatalf("ParseOrigin failed: %v", err)
	}
	// Route requests from https://127.0.0.1 to srv's ephemeral port.
	testClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			clone := req.Clone(req.Context())
			clone.URL.Host = strings.TrimPrefix(srv.URL, "https://")
			return srv.Client().Transport.RoundTrip(clone)
		}),
	}
	rest, err := twentyrest.NewForTest(origin, "secret", testClient)
	if err != nil {
		t.Fatalf("NewForTest failed: %v", err)
	}
	svc.clients[orgID] = &orgClient{Client: &Client{rest: rest}, connID: connID}

	stage := "SQL"
	status := "interested"
	if _, xerr := svc.UpdateContactRecord(context.Background(), orgID, contactID, &models.UpdateCRMContact{LifecycleStage: &stage}); xerr == nil {
		t.Fatal("expected unmapped lifecycle_stage to return error")
	}

	repo.settings.Config.FieldMap["lifecycle_stage"] = "warmblyStage"
	repo.settings.Config.FieldMap["lead_status"] = "warmblyStatus"
	svc.Forget(orgID)
	svc.clients[orgID] = &orgClient{Client: &Client{rest: rest}, connID: connID}

	view, xerr := svc.UpdateContactRecord(context.Background(), orgID, contactID, &models.UpdateCRMContact{
		LifecycleStage: &stage,
		LeadStatus:     &status,
	})
	if xerr != nil {
		t.Fatalf("UpdateContactRecord failed: %v", xerr)
	}
	if patchBody["warmblyStage"] != "SQL" || patchBody["warmblyStatus"] != "interested" {
		t.Fatalf("expected mapped fields in PATCH body, got %#v", patchBody)
	}
	if view.LifecycleStage == nil || view.LifecycleStage.Value != "SQL" || view.LeadStatus == nil || view.LeadStatus.Value != "interested" {
		t.Fatalf("expected updated lifecycle/status in ContactView, got %+v", view)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

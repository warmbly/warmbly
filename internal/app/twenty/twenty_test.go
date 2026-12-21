package twenty

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/errx"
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

func (r *updateContactRepo) ListOwners(context.Context, uuid.UUID, models.CRMProvider) ([]models.CRMOwner, error) {
	return nil, nil
}

func (r *updateContactRepo) UpsertContactRecord(_ context.Context, rec *models.CRMContactRecord) error {
	r.saved = rec
	return nil
}

type updateContactConns struct {
	origin string
	apiKey string
	conn   *models.IntegrationConnection
}

func (c *updateContactConns) GetConnection(context.Context, uuid.UUID, uuid.UUID) (*models.IntegrationConnection, error) {
	return c.conn, nil
}

func (c *updateContactConns) ConnectionConfig(context.Context, uuid.UUID, uuid.UUID) (map[string]any, *models.IntegrationConnection, error) {
	key := c.apiKey
	if key == "" {
		key = "secret"
	}
	return map[string]any{"origin": c.origin, "api_key": key}, c.conn, nil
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

	// Point NewClientForWorkspace at a test server by validating PersonUpdate.MarshalJSON directly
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
			Provider:       provider,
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
			Provider:       provider,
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
	digest := credentialDigest("https://crm.example.test", "secret")
	wsKey := workspaceBudgetKey(repo.target, connID)
	svc.clients[orgID] = &orgClient{Client: &Client{rest: rest}, connID: connID, credDigest: digest, workspaceKey: wsKey}

	stage := "SQL"
	status := "interested"
	if _, xerr := svc.UpdateContactRecord(context.Background(), orgID, contactID, &models.UpdateCRMContact{LifecycleStage: &stage}); xerr == nil {
		t.Fatal("expected unmapped lifecycle_stage to return error")
	}

	repo.settings.Config.FieldMap["lifecycle_stage"] = "warmblyStage"
	repo.settings.Config.FieldMap["lead_status"] = "warmblyStatus"
	svc.Forget(orgID)
	svc.clients[orgID] = &orgClient{Client: &Client{rest: rest}, connID: connID, credDigest: digest, workspaceKey: wsKey}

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

func TestRefreshContactPreservesMappedFields(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	extID := uuid.New()
	ownerID := uuid.New()

	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"person":{"id":"`+extID.String()+`","name":{"firstName":"Ada"},"emails":{"primaryEmail":"ada@example.test"},"warmblyOwner":"`+ownerID.String()+`","warmblyStage":"SQL","warmblyStatus":"interested"}},"errors":[]}`)
	}))
	defer srv.Close()

	repo := &updateContactRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
			Config: models.CRMProviderConfig{FieldMap: map[string]string{
				"owner":           "warmblyOwner",
				"lifecycle_stage": "warmblyStage",
				"lead_status":     "warmblyStatus",
			}},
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
			Provider:       provider,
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
	origin, _ := twentyrest.ParseOrigin("https://127.0.0.1")
	testClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			clone := req.Clone(req.Context())
			clone.URL.Host = strings.TrimPrefix(srv.URL, "https://")
			return srv.Client().Transport.RoundTrip(clone)
		}),
	}
	rest, _ := twentyrest.NewForTest(origin, "secret", testClient)
	svc.clients[orgID] = &orgClient{
		Client:       &Client{rest: rest},
		connID:       connID,
		credDigest:   credentialDigest("https://crm.example.test", "secret"),
		workspaceKey: workspaceBudgetKey(repo.target, connID),
	}

	view, xerr := svc.RefreshContact(context.Background(), orgID, contactID)
	if xerr != nil {
		t.Fatalf("RefreshContact failed: %v", xerr)
	}
	if view.Owner == nil || view.Owner.ExternalID != ownerID.String() {
		t.Fatalf("expected owner %s preserved in ContactView, got %+v", ownerID, view.Owner)
	}
	if view.LifecycleStage == nil || view.LifecycleStage.Value != "SQL" {
		t.Fatalf("expected lifecycle_stage SQL preserved, got %+v", view.LifecycleStage)
	}
	if view.LeadStatus == nil || view.LeadStatus.Value != "interested" {
		t.Fatalf("expected lead_status interested preserved, got %+v", view.LeadStatus)
	}
}

func TestServiceClientRefreshesOnAPIKeyRotation(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	conns := &updateContactConns{
		origin: "https://crm.example.test",
		apiKey: "key-v1",
		conn: &models.IntegrationConnection{
			ID:             connID,
			OrganizationID: orgID,
			Provider:       models.IntegrationTwenty,
		},
	}
	svc := New(Deps{Connections: conns})
	c1, xerr := svc.client(context.Background(), orgID, connID)
	if xerr != nil {
		t.Fatalf("first client failed: %v", xerr)
	}
	c1Again, xerr := svc.client(context.Background(), orgID, connID)
	if xerr != nil || c1Again != c1 {
		t.Fatalf("expected cached client reuse when key is unchanged")
	}

	conns.apiKey = "key-v2"
	c2, xerr := svc.client(context.Background(), orgID, connID)
	if xerr != nil {
		t.Fatalf("rotated client failed: %v", xerr)
	}
	if c2 == c1 {
		t.Fatal("expected new client after API key rotation")
	}
}

func TestDrainerWiredWithClientFactory(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	conns := &updateContactConns{
		origin: "https://crm.example.test",
		apiKey: "key-v1",
		conn: &models.IntegrationConnection{
			ID:             connID,
			OrganizationID: orgID,
			Provider:       models.IntegrationTwenty,
		},
	}
	svc := New(Deps{Connections: conns})
	if svc.drainer == nil || svc.drainer.ClientFactory == nil {
		t.Fatal("expected Service.New to wire Drainer.ClientFactory")
	}
	c, err := svc.drainer.ClientFactory(context.Background(), orgID, connID)
	if err != nil || c == nil {
		t.Fatalf("Drainer.ClientFactory failed: err=%v c=%v", err, c)
	}
}

func TestRefreshContactClearsExplicitlyClearedFields(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	extID := uuid.New()
	ownerID := uuid.New()

	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		// warmblyStage is explicitly null, warmblyStatus is explicitly empty, warmblyOwner is omitted.
		_, _ = io.WriteString(w, `{"data":{"person":{"id":"`+extID.String()+`","name":{"firstName":"Ada"},"emails":{"primaryEmail":"ada@example.test"},"warmblyStage":null,"warmblyStatus":""}},"errors":[]}`)
	}))
	defer srv.Close()

	repo := &updateContactRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
			Config: models.CRMProviderConfig{FieldMap: map[string]string{
				"owner":           "warmblyOwner",
				"lifecycle_stage": "warmblyStage",
				"lead_status":     "warmblyStatus",
			}},
		},
		target: &models.TwentyTargetBinding{
			OrganizationID: orgID,
			ConnectionID:   &connID,
			State:          models.TwentyTargetActive,
			Generation:     1,
		},
		rec: &models.CRMContactRecord{
			OrganizationID:  orgID,
			ContactID:       contactID,
			Provider:        provider,
			ExternalID:      extID.String(),
			OwnerExternalID: ownerID.String(),
			LifecycleStage:  "SQL",
			LeadStatus:      "interested",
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
	origin, _ := twentyrest.ParseOrigin("https://127.0.0.1")
	testClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			clone := req.Clone(req.Context())
			clone.URL.Host = strings.TrimPrefix(srv.URL, "https://")
			return srv.Client().Transport.RoundTrip(clone)
		}),
	}
	rest, _ := twentyrest.NewForTest(origin, "secret", testClient)
	svc.clients[orgID] = &orgClient{
		Client:       &Client{rest: rest},
		connID:       connID,
		credDigest:   credentialDigest("https://crm.example.test", "secret"),
		workspaceKey: workspaceBudgetKey(repo.target, connID),
	}

	view, xerr := svc.RefreshContact(context.Background(), orgID, contactID)
	if xerr != nil {
		t.Fatalf("RefreshContact failed: %v", xerr)
	}
	if view.LifecycleStage != nil {
		t.Fatalf("expected explicitly null lifecycle_stage to be cleared, got %+v", view.LifecycleStage)
	}
	if view.LeadStatus != nil {
		t.Fatalf("expected explicitly empty lead_status to be cleared, got %+v", view.LeadStatus)
	}
	if view.Owner == nil || view.Owner.ExternalID != ownerID.String() {
		t.Fatalf("expected absent owner field to remain unchanged, got %+v", view.Owner)
	}
}

func TestWorkspaceBudgetKeyPrefersWorkspaceID(t *testing.T) {
	conn1 := uuid.New()
	conn2 := uuid.New()
	target := &models.TwentyTargetBinding{WorkspaceID: "ws-shared-123"}
	if got1, got2 := workspaceBudgetKey(target, conn1), workspaceBudgetKey(target, conn2); got1 != "ws-shared-123" || got1 != got2 {
		t.Fatalf("expected shared workspace ID budget key, got %q and %q", got1, got2)
	}
	if got := workspaceBudgetKey(&models.TwentyTargetBinding{}, conn1); got != conn1.String() {
		t.Fatalf("expected connection ID fallback when WorkspaceID empty, got %q", got)
	}
}

type onEventRepo struct {
	repository.CRMProviderRepository
	settings *repository.CRMSettingsRow
	target   *models.TwentyTargetBinding
	enqueued []*models.CRMSyncJob
}

func (r *onEventRepo) GetSettings(context.Context, uuid.UUID) (*repository.CRMSettingsRow, error) {
	return r.settings, nil
}

func (r *onEventRepo) GetTwentyTarget(context.Context, uuid.UUID) (*models.TwentyTargetBinding, error) {
	return r.target, nil
}

func (r *onEventRepo) EnqueueJob(_ context.Context, job *models.CRMSyncJob) error {
	r.enqueued = append(r.enqueued, job)
	return nil
}

func TestOnEventReadsAuthoritativeSettingsWhenCacheIsStale(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	repo := &onEventRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
		},
		target: &models.TwentyTargetBinding{
			OrganizationID: orgID,
			ConnectionID:   &connID,
			State:          models.TwentyTargetActive,
			Generation:     1,
		},
	}
	svc := New(Deps{Repo: repo})
	// Simulate stale native cache in consumer before backend activation propagates.
	svc.mu.Lock()
	svc.settings[orgID] = cachedSettings{
		row: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: models.CRMProviderNative},
		at:  time.Now(),
	}
	svc.mu.Unlock()

	svc.OnEvent(context.Background(), orgID, models.WebhookEventCampaignReplyReceived, map[string]any{
		"intent":        string(models.ReplyIntentPositive),
		"contact_id":    contactID.String(),
		"contact_email": "ada@example.test",
	})
	if len(repo.enqueued) != 1 || repo.enqueued[0].Kind != models.CRMJobReplyOutcome {
		t.Fatalf("expected OnEvent to enqueue reply outcome despite stale cache, got %+v", repo.enqueued)
	}
}

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

type targetCountRepo struct {
	repository.CRMProviderRepository
	settings   *repository.CRMSettingsRow
	target     *models.TwentyTargetBinding
	targetHits int
}

func (r *targetCountRepo) GetSettings(context.Context, uuid.UUID) (*repository.CRMSettingsRow, error) {
	return r.settings, nil
}

func (r *targetCountRepo) GetTwentyTarget(context.Context, uuid.UUID) (*models.TwentyTargetBinding, error) {
	r.targetHits++
	return r.target, nil
}

func TestSelectedClientQueriesTargetOnce(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	repo := &targetCountRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
		},
		target: &models.TwentyTargetBinding{
			OrganizationID: orgID,
			ConnectionID:   &connID,
			WorkspaceID:    "ws-1",
			State:          models.TwentyTargetActive,
			Generation:     1,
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

	if _, _, xerr := svc.selectedClient(context.Background(), orgID); xerr != nil {
		t.Fatalf("first selectedClient failed: %v", xerr)
	}
	if repo.targetHits != 1 {
		t.Fatalf("expected 1 GetTwentyTarget call on miss, got %d", repo.targetHits)
	}
	if _, _, xerr := svc.selectedClient(context.Background(), orgID); xerr != nil {
		t.Fatalf("second selectedClient failed: %v", xerr)
	}
	if repo.targetHits != 2 {
		t.Fatalf("expected 2 total GetTwentyTarget calls after cache hit, got %d", repo.targetHits)
	}
}

type cutoverDriftRepo struct {
	repository.CRMProviderRepository
	run       *models.TwentyCutoverRun
	settings  *repository.CRMSettingsRow
	activated bool
}

func (r *cutoverDriftRepo) GetTwentyCutoverRun(context.Context, uuid.UUID, uuid.UUID) (*models.TwentyCutoverRun, error) {
	return r.run, nil
}

func (r *cutoverDriftRepo) GetSettings(context.Context, uuid.UUID) (*repository.CRMSettingsRow, error) {
	return r.settings, nil
}

func (r *cutoverDriftRepo) ActivateTwentyCutoverTx(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, string, string, *repository.CRMSettingsRow) (*models.TwentyTargetBinding, error) {
	r.activated = true
	return nil, nil
}

func TestCutoverActivateRejectsConcurrentSettingsUpdate(t *testing.T) {
	orgID := uuid.New()
	runID := uuid.New()
	token := uuid.New()
	t0 := time.Date(2026, 4, 1, 10, 0, 0, 0, time.UTC)
	t1 := t0.Add(5 * time.Second)
	repo := &cutoverDriftRepo{
		run: &models.TwentyCutoverRun{
			ID:                      runID,
			OrganizationID:          orgID,
			ConnectionID:            uuid.New(),
			Generation:              1,
			StartingProvider:        models.CRMProviderNative,
			StartingSettingsUpdated: &t0,
			State:                   models.TwentyCutoverReadyForReview,
			ReviewToken:             token,
		},
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       models.CRMProviderNative,
			UpdatedAt:      t1,
		},
	}
	cutover := &CutoverService{Repo: repo}
	_, xerr := cutover.Activate(context.Background(), orgID, runID, token)
	if xerr == nil || xerr.Code != errx.Conflict {
		t.Fatalf("expected Conflict error on drifted settings, got %v", xerr)
	}
	if repo.activated {
		t.Fatal("expected ActivateTwentyCutoverTx not to be called when settings drifted")
	}
}

type pullOppRepo struct {
	repository.CRMProviderRepository
	cp              *models.TwentyPullCheckpoint
	pipelineID      uuid.UUID
	mirroredStgs    []string
	mirroredDeal    *repository.MirrorDeal
	stageErr        error
	checkpointCalls int
}

func (r *pullOppRepo) GetTwentyCheckpoint(context.Context, uuid.UUID, int64, string) (*models.TwentyPullCheckpoint, error) {
	return r.cp, nil
}

func (r *pullOppRepo) ClaimTwentyCheckpoint(context.Context, *models.TwentyPullCheckpoint, time.Duration) (uuid.UUID, bool, error) {
	return uuid.New(), true, nil
}

func (r *pullOppRepo) SaveTwentyCheckpoint(_ context.Context, cp *models.TwentyPullCheckpoint, _ uuid.UUID) (bool, error) {
	r.cp = cp
	return true, nil
}

func (r *pullOppRepo) WithTwentyCheckpoint(_ context.Context, cp *models.TwentyPullCheckpoint, _ uuid.UUID, mirror repository.TwentyCheckpointMirror) (bool, error) {
	r.checkpointCalls++
	if err := mirror(context.Background(), nil); err != nil {
		return false, err
	}
	r.cp = cp
	return true, nil
}

func (r *pullOppRepo) MirrorPipeline(context.Context, uuid.UUID, models.CRMProvider, string, string, int) (uuid.UUID, error) {
	return r.pipelineID, nil
}

func (r *pullOppRepo) MirrorStage(_ context.Context, _ uuid.UUID, _ uuid.UUID, _ models.CRMProvider, extID, _ string, _ string, _ int, _ map[string]any) (uuid.UUID, error) {
	if r.stageErr != nil && extID == "QUALIFIED" {
		return uuid.Nil, r.stageErr
	}
	r.mirroredStgs = append(r.mirroredStgs, extID)
	return uuid.New(), nil
}

func (r *pullOppRepo) GetLinkByExternal(context.Context, uuid.UUID, models.CRMProvider, string, string) (*models.CRMExternalLink, error) {
	return nil, nil
}

func (r *pullOppRepo) MirrorDealTx(_ context.Context, _ pgx.Tx, d *repository.MirrorDeal) (uuid.UUID, bool, error) {
	r.mirroredDeal = d
	return uuid.New(), true, nil
}

func TestPullOpportunitiesMirrorsCustomStagesAndUsesWindowFilter(t *testing.T) {
	orgID := uuid.New()
	oppID := uuid.New()
	pipelineID := uuid.New()

	var gotFilter string
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotFilter = r.URL.Query().Get("filter")
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"opportunities":[{"id":"`+oppID.String()+`","name":"Custom Deal","stage":"QUALIFIED"}]},"pageInfo":{"hasNextPage":false},"errors":[]}`)
	}))
	defer srv.Close()

	origin, err := twentyrest.ParseOrigin("https://127.0.0.1")
	if err != nil {
		t.Fatalf("ParseOrigin failed: %v", err)
	}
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
	client := &Client{rest: rest}

	repo := &pullOppRepo{pipelineID: pipelineID}
	puller := &Puller{Deps: PullDeps{CRM: repo, Checkpoints: repo}}
	target := &models.TwentyTargetBinding{
		OrganizationID:        orgID,
		Generation:            1,
		ConfigurationRevision: 1,
		State:                 models.TwentyTargetActive,
	}
	if err := puller.pullOpportunities(context.Background(), orgID, target, nil, client); err != nil {
		t.Fatalf("pullOpportunities failed: %v", err)
	}
	if !strings.Contains(gotFilter, "updatedAt[lt]:") {
		t.Fatalf("expected windowFilter with updatedAt[lt]:, got %q", gotFilter)
	}
	var sawQualified bool
	for _, st := range repo.mirroredStgs {
		if st == "QUALIFIED" {
			sawQualified = true
			break
		}
	}
	if !sawQualified {
		t.Fatalf("expected QUALIFIED stage to be mirrored, got %v", repo.mirroredStgs)
	}
	if repo.mirroredDeal == nil || repo.mirroredDeal.StageID == uuid.Nil {
		t.Fatalf("expected mirrored deal with resolved stage ID, got %+v", repo.mirroredDeal)
	}
}

func TestPullOpportunitiesAbortsCheckpointOnMirrorStageError(t *testing.T) {
	orgID := uuid.New()
	oppID := uuid.New()
	pipelineID := uuid.New()

	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"opportunities":[{"id":"`+oppID.String()+`","name":"Custom Deal","stage":"QUALIFIED"}]},"pageInfo":{"hasNextPage":false},"errors":[]}`)
	}))
	defer srv.Close()

	origin, _ := twentyrest.ParseOrigin("https://127.0.0.1")
	testClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			clone := req.Clone(req.Context())
			clone.URL.Host = strings.TrimPrefix(srv.URL, "https://")
			return srv.Client().Transport.RoundTrip(clone)
		}),
	}
	rest, _ := twentyrest.NewForTest(origin, "secret", testClient)
	client := &Client{rest: rest}

	repo := &pullOppRepo{pipelineID: pipelineID, stageErr: errors.New("db unavailable")}
	puller := &Puller{Deps: PullDeps{CRM: repo, Checkpoints: repo}}
	target := &models.TwentyTargetBinding{
		OrganizationID:        orgID,
		Generation:            1,
		ConfigurationRevision: 1,
		State:                 models.TwentyTargetActive,
	}
	if err := puller.pullOpportunities(context.Background(), orgID, target, nil, client); err == nil {
		t.Fatal("expected pullOpportunities to fail when MirrorStage fails")
	}
	if repo.checkpointCalls != 0 {
		t.Fatalf("expected checkpoint not to advance on MirrorStage failure, got %d calls", repo.checkpointCalls)
	}
}

type dealReconcileRepo struct {
	repository.CRMProviderRepository
	settings *repository.CRMSettingsRow
	target   *models.TwentyTargetBinding
	enqueued []*models.CRMSyncJob
}

func (r *dealReconcileRepo) GetSettings(context.Context, uuid.UUID) (*repository.CRMSettingsRow, error) {
	return r.settings, nil
}

func (r *dealReconcileRepo) GetTwentyTarget(context.Context, uuid.UUID) (*models.TwentyTargetBinding, error) {
	return r.target, nil
}

func (r *dealReconcileRepo) GetLinkByLocal(context.Context, uuid.UUID, models.CRMProvider, string, uuid.UUID) (*models.CRMExternalLink, error) {
	return &models.CRMExternalLink{ExternalID: "NEW"}, nil
}

func (r *dealReconcileRepo) PrepareTwentyOperation(context.Context, uuid.UUID, int64, int64, string, uuid.UUID) (*models.TwentyOperation, error) {
	return nil, errors.New("operation store busy")
}

func (r *dealReconcileRepo) EnqueueJob(_ context.Context, job *models.CRMSyncJob) error {
	r.enqueued = append(r.enqueued, job)
	return nil
}

func TestPushDealCreateEnqueuesReconcileOnSyncPending(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	dealID := uuid.New()
	stageID := uuid.New()
	repo := &dealReconcileRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
		},
		target: &models.TwentyTargetBinding{
			OrganizationID: orgID,
			ConnectionID:   &connID,
			State:          models.TwentyTargetActive,
			Generation:     1,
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
	ext := NewCRMExternal(repo, conns)
	xerr := ext.PushDealCreate(context.Background(), orgID, &models.Deal{
		ID:      dealID,
		Name:    "Acme Deal",
		StageID: stageID,
	})
	if xerr == nil || xerr.Identifier != "crm_sync_pending" {
		t.Fatalf("expected crm_sync_pending error, got %v", xerr)
	}
	if len(repo.enqueued) != 1 || repo.enqueued[0].Kind != models.CRMJobPushDeal || repo.enqueued[0].DedupeKey != "twenty:reconcile:deal:"+dealID.String() {
		t.Fatalf("expected deal reconcile job enqueued, got %+v", repo.enqueued)
	}
}

func TestSettingsRowCapsCacheSize(t *testing.T) {
	repo := &onEventRepo{
		settings: &repository.CRMSettingsRow{Provider: models.CRMProviderNative},
	}
	svc := New(Deps{Repo: repo})
	for i := 0; i < maxCachedSettings+20; i++ {
		if _, err := svc.settingsRow(context.Background(), uuid.New()); err != nil {
			t.Fatalf("settingsRow failed: %v", err)
		}
	}
	svc.mu.Lock()
	n := len(svc.settings)
	svc.mu.Unlock()
	if n > maxCachedSettings {
		t.Fatalf("expected s.settings len <= %d, got %d", maxCachedSettings, n)
	}
}

func TestParseAndFormatPersonPhones(t *testing.T) {
	cases := []struct {
		raw     string
		wantOK  bool
		want    PersonPhones
		wantFmt string
	}{
		{
			raw:     "+1 (202) 555-0101",
			wantOK:  true,
			want:    PersonPhones{PrimaryPhoneNumber: "2025550101", PrimaryPhoneCountryCode: "US", PrimaryPhoneCallingCode: "+1"},
			wantFmt: "+12025550101",
		},
		{
			raw:     "+44 20 7946 0958",
			wantOK:  true,
			want:    PersonPhones{PrimaryPhoneNumber: "2079460958", PrimaryPhoneCountryCode: "GB", PrimaryPhoneCallingCode: "+44"},
			wantFmt: "+442079460958",
		},
		{
			raw:     "(202) 555-0199",
			wantOK:  true,
			want:    PersonPhones{PrimaryPhoneNumber: "2025550199", PrimaryPhoneCountryCode: "US", PrimaryPhoneCallingCode: "+1"},
			wantFmt: "+12025550199",
		},
		{raw: "ext 123", wantOK: false},
		{raw: "", wantOK: false},
		{raw: "123", wantOK: false},
	}
	for _, tc := range cases {
		got, ok := parsePersonPhones(tc.raw)
		if ok != tc.wantOK {
			t.Fatalf("parsePersonPhones(%q) ok = %v, want %v (got %+v)", tc.raw, ok, tc.wantOK, got)
		}
		if !ok {
			continue
		}
		if got.PrimaryPhoneNumber != tc.want.PrimaryPhoneNumber || got.PrimaryPhoneCountryCode != tc.want.PrimaryPhoneCountryCode || got.PrimaryPhoneCallingCode != tc.want.PrimaryPhoneCallingCode {
			t.Fatalf("parsePersonPhones(%q) = %+v, want %+v", tc.raw, got, tc.want)
		}
		if fmtStr := formatPersonPhone(got); fmtStr != tc.wantFmt {
			t.Fatalf("formatPersonPhone(%+v) = %q, want %q", got, fmtStr, tc.wantFmt)
		}
	}
}

func TestPersonPatchPhoneNormalization(t *testing.T) {
	samePhone := "+1 202-555-0101"
	remote := Person{
		Name:   PersonName{FirstName: "Ada"},
		Phones: PersonPhones{PrimaryPhoneNumber: "2025550101", PrimaryPhoneCountryCode: "US", PrimaryPhoneCallingCode: "+1"},
	}
	if patch := personPatch(ContactProjection{Phone: &samePhone}, remote); patch != nil {
		t.Fatalf("expected no-op patch for equivalent phone, got %+v", patch)
	}

	changedPhone := "+44 20 7946 0958"
	remoteWithAdd := remote
	remoteWithAdd.Phones.AdditionalPhones = []PersonPhone{{Number: "2025550199", CountryCode: "US", CallingCode: "+1"}}
	patch := personPatch(ContactProjection{Phone: &changedPhone}, remoteWithAdd)
	if patch == nil || patch.Phones == nil {
		t.Fatalf("expected phone patch, got %+v", patch)
	}
	if patch.Phones.PrimaryPhoneNumber != "2079460958" || patch.Phones.PrimaryPhoneCountryCode != "GB" || patch.Phones.PrimaryPhoneCallingCode != "+44" {
		t.Fatalf("unexpected patched phones: %+v", patch.Phones)
	}
	if len(patch.Phones.AdditionalPhones) != 1 || patch.Phones.AdditionalPhones[0].Number != "2025550199" {
		t.Fatalf("expected AdditionalPhones preserved, got %+v", patch.Phones.AdditionalPhones)
	}
}

func TestUpsertPersonPhoneValidationHTTP(t *testing.T) {
	var createdPayloads []map[string]any
	client := testClient(t, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/rest/people"):
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"data":{"people":[]},"pageInfo":{"hasNextPage":false}}`))
		case r.Method == http.MethodPost && r.URL.Path == "/rest/people":
			raw, _ := io.ReadAll(r.Body)
			var body map[string]any
			if err := json.Unmarshal(raw, &body); err != nil {
				t.Fatalf("unmarshal create body: %v", err)
			}
			if phones, ok := body["phones"].(map[string]any); ok {
				cc, _ := phones["primaryPhoneCountryCode"].(string)
				call, _ := phones["primaryPhoneCallingCode"].(string)
				if cc == "" || call == "" {
					w.WriteHeader(http.StatusBadRequest)
					_, _ = w.Write([]byte(`{"messages":["primaryPhoneCountryCode must be valid"]}`))
					return
				}
			}
			createdPayloads = append(createdPayloads, body)
			id, _ := body["id"].(string)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusCreated)
			_, _ = w.Write([]byte(`{"data":{"createPerson":{"id":"` + id + `"}}}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	orgID := uuid.New()

	// Valid phone populates composite and succeeds with 201.
	validPhone := "+1 (202) 555-0101"
	res, err := (&PeopleService{Operations: &peopleTestStore{}}).UpsertPerson(
		context.Background(),
		orgID,
		activeTarget(orgID),
		client,
		ContactProjection{LocalID: uuid.New(), PrimaryEmail: "valid@example.test", Phone: &validPhone},
		1,
	)
	if err != nil || res.Action != "created" {
		t.Fatalf("valid phone UpsertPerson failed: res=%+v err=%v", res, err)
	}

	// Unparseable phone is omitted cleanly so CreatePerson still succeeds.
	invalidPhone := "ext 102"
	res, err = (&PeopleService{Operations: &peopleTestStore{}}).UpsertPerson(
		context.Background(),
		orgID,
		activeTarget(orgID),
		client,
		ContactProjection{LocalID: uuid.New(), PrimaryEmail: "invalid@example.test", Phone: &invalidPhone},
		1,
	)
	if err != nil || res.Action != "created" {
		t.Fatalf("invalid phone UpsertPerson failed: res=%+v err=%v", res, err)
	}
	if len(createdPayloads) != 2 {
		t.Fatalf("expected 2 created payloads, got %d", len(createdPayloads))
	}
	if _, hasPhones := createdPayloads[1]["phones"]; hasPhones {
		t.Fatalf("expected invalid phone to omit phones field, got %+v", createdPayloads[1]["phones"])
	}
}

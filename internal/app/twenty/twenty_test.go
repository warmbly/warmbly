package twenty

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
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

func TestPeoplePusherWiredWithClientFactory(t *testing.T) {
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
	pusher := svc.PeoplePusher()
	if pusher.ClientFactory == nil {
		t.Fatal("expected Service.PeoplePusher to wire ClientFactory")
	}
	c, err := pusher.ClientFactory(context.Background(), orgID, connID)
	if err != nil || c == nil {
		t.Fatalf("PeoplePusher.ClientFactory failed: err=%v c=%v", err, c)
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

func (r *cutoverDriftRepo) ActivateTwentyCutoverTx(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, string, string, *time.Time, *repository.CRMSettingsRow) (*models.TwentyTargetBinding, error) {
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
func (r *pullOppRepo) LinksForExternal(context.Context, uuid.UUID, models.CRMProvider, string, []string) (map[string]models.CRMExternalLink, error) {
	return map[string]models.CRMExternalLink{}, nil
}

func (r *pullOppRepo) MirrorDealTx(_ context.Context, _ pgx.Tx, d *repository.MirrorDeal) (uuid.UUID, bool, error) {
	r.mirroredDeal = d
	return uuid.New(), true, nil
}

func (r *pullOppRepo) SetCursor(context.Context, uuid.UUID, models.CRMProvider, string, *time.Time, string) error {
	return nil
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
	ext := New(Deps{Repo: repo, Connections: conns})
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

type auditBatchRepo struct {
	repository.CRMProviderRepository
	settings        *repository.CRMSettingsRow
	target          *models.TwentyTargetBinding
	idsByEmail      map[string]uuid.UUID
	batchRecords    map[uuid.UUID]*models.CRMContactRecord
	batchCalls      int
	singleCalls     int
	upsertedRecords []*models.CRMContactRecord
	deletedRecords  []string
	deletedMirrored []string
	archivedStale   [][]uuid.UUID
	enqueuedJobs    []*models.CRMSyncJob
	cutoverRun      *models.TwentyCutoverRun
	cancelledRunID  uuid.UUID
	createdRun      *models.TwentyCutoverRun
	linksByLocal    map[uuid.UUID]*models.CRMExternalLink
	owners          []models.CRMOwner
	ownerByUser     map[uuid.UUID]string
}

func (r *auditBatchRepo) GetSettings(context.Context, uuid.UUID) (*repository.CRMSettingsRow, error) {
	return r.settings, nil
}
func (r *auditBatchRepo) GetTwentyTarget(context.Context, uuid.UUID) (*models.TwentyTargetBinding, error) {
	return r.target, nil
}
func (r *auditBatchRepo) ContactIDsByEmail(context.Context, uuid.UUID, []string) (map[string]uuid.UUID, error) {
	return r.idsByEmail, nil
}
func (r *auditBatchRepo) GetLinkByExternal(context.Context, uuid.UUID, models.CRMProvider, string, string) (*models.CRMExternalLink, error) {
	return nil, nil
}
func (r *auditBatchRepo) LinksForExternal(context.Context, uuid.UUID, models.CRMProvider, string, []string) (map[string]models.CRMExternalLink, error) {
	return map[string]models.CRMExternalLink{}, nil
}
func (r *auditBatchRepo) GetContactRecord(context.Context, uuid.UUID, uuid.UUID, models.CRMProvider) (*models.CRMContactRecord, error) {
	r.singleCalls++
	return nil, nil
}
func (r *auditBatchRepo) GetContactRecordsByIDsTx(_ context.Context, _ pgx.Tx, _ uuid.UUID, _ models.CRMProvider, ids []uuid.UUID) (map[uuid.UUID]*models.CRMContactRecord, error) {
	r.batchCalls++
	out := make(map[uuid.UUID]*models.CRMContactRecord, len(ids))
	for _, id := range ids {
		if rec, ok := r.batchRecords[id]; ok {
			out[id] = rec
		}
	}
	return out, nil
}
func (r *auditBatchRepo) UpsertContactRecord(_ context.Context, rec *models.CRMContactRecord) error {
	r.upsertedRecords = append(r.upsertedRecords, rec)
	return nil
}
func (r *auditBatchRepo) UpsertContactRecordTx(_ context.Context, _ pgx.Tx, rec *models.CRMContactRecord) error {
	r.upsertedRecords = append(r.upsertedRecords, rec)
	return nil
}
func (r *auditBatchRepo) UpsertLink(context.Context, *models.CRMExternalLink) error {
	return nil
}
func (r *auditBatchRepo) UpsertLinkTx(context.Context, pgx.Tx, *models.CRMExternalLink) error {
	return nil
}
func (r *auditBatchRepo) UpdateContactFields(context.Context, uuid.UUID, uuid.UUID, map[string]string, map[string]string) error {
	return nil
}
func (r *auditBatchRepo) UpdateContactFieldsTx(context.Context, pgx.Tx, uuid.UUID, uuid.UUID, map[string]string, map[string]string) error {
	return nil
}
func (r *auditBatchRepo) DeleteContactRecord(_ context.Context, _ uuid.UUID, _ models.CRMProvider, extID string) error {
	r.deletedRecords = append(r.deletedRecords, extID)
	return nil
}
func (r *auditBatchRepo) DeleteContactRecordTx(_ context.Context, _ pgx.Tx, _ uuid.UUID, _ models.CRMProvider, extID string) error {
	r.deletedRecords = append(r.deletedRecords, extID)
	return nil
}
func (r *auditBatchRepo) DeleteMirrored(_ context.Context, _ uuid.UUID, _ models.CRMProvider, objType, extID string) error {
	r.deletedMirrored = append(r.deletedMirrored, objType+":"+extID)
	return nil
}
func (r *auditBatchRepo) DeleteMirroredTx(_ context.Context, _ pgx.Tx, _ uuid.UUID, _ models.CRMProvider, objType, extID string) error {
	r.deletedMirrored = append(r.deletedMirrored, objType+":"+extID)
	return nil
}
func (r *auditBatchRepo) EnqueueJob(_ context.Context, job *models.CRMSyncJob) error {
	r.enqueuedJobs = append(r.enqueuedJobs, job)
	return nil
}
func (r *auditBatchRepo) OrgForConnection(context.Context, models.CRMProvider, uuid.UUID) (uuid.UUID, error) {
	if r.settings != nil {
		return r.settings.OrganizationID, nil
	}
	return uuid.Nil, nil
}
func (r *auditBatchRepo) GetActiveTwentyCutoverRun(context.Context, uuid.UUID) (*models.TwentyCutoverRun, error) {
	return r.cutoverRun, nil
}
func (r *auditBatchRepo) UpdateTwentyCutoverRunState(_ context.Context, _ uuid.UUID, runID uuid.UUID, _ models.TwentyCutoverState, to models.TwentyCutoverState, _ map[string]int64, _ string) (bool, error) {
	if to == models.TwentyCutoverCancelled {
		r.cancelledRunID = runID
	}
	return true, nil
}
func (r *auditBatchRepo) CreateTwentyCutoverRun(_ context.Context, run *models.TwentyCutoverRun) error {
	r.createdRun = run
	return nil
}
func (r *auditBatchRepo) GetTwentyCheckpoint(context.Context, uuid.UUID, int64, string) (*models.TwentyPullCheckpoint, error) {
	return nil, nil
}
func (r *auditBatchRepo) ClaimTwentyCheckpoint(context.Context, *models.TwentyPullCheckpoint, time.Duration) (uuid.UUID, bool, error) {
	return uuid.New(), true, nil
}
func (r *auditBatchRepo) WithTwentyCheckpoint(_ context.Context, _ *models.TwentyPullCheckpoint, _ uuid.UUID, mirror repository.TwentyCheckpointMirror) (bool, error) {
	if err := mirror(context.Background(), nil); err != nil {
		return false, err
	}
	return true, nil
}
func (r *auditBatchRepo) UpsertTwentyRelationLinkTx(context.Context, pgx.Tx, *models.TwentyRelationLink) error {
	return nil
}
func (r *auditBatchRepo) ArchiveStaleTwentyRelationLinksTx(_ context.Context, _ pgx.Tx, _ uuid.UUID, _ int64, _ string, keep []uuid.UUID) error {
	r.archivedStale = append(r.archivedStale, keep)
	return nil
}

func (r *auditBatchRepo) ArchiveStaleTwentyRelationLinksBeforeTx(_ context.Context, _ pgx.Tx, _ uuid.UUID, _ int64, _ string, _ time.Time) error {
	return nil
}
func (r *auditBatchRepo) SetCursor(context.Context, uuid.UUID, models.CRMProvider, string, *time.Time, string) error {
	return nil
}
func (r *auditBatchRepo) GetLinkByLocal(_ context.Context, _ uuid.UUID, _ models.CRMProvider, _ string, id uuid.UUID) (*models.CRMExternalLink, error) {
	if r.linksByLocal != nil {
		return r.linksByLocal[id], nil
	}
	return nil, nil
}
func (r *auditBatchRepo) LinksForLocal(_ context.Context, _ uuid.UUID, _ models.CRMProvider, _ string, ids []uuid.UUID) (map[uuid.UUID]models.CRMExternalLink, error) {
	out := map[uuid.UUID]models.CRMExternalLink{}
	for _, id := range ids {
		if l := r.linksByLocal[id]; l != nil {
			out[id] = *l
		}
	}
	return out, nil
}
func (r *auditBatchRepo) ListOwners(context.Context, uuid.UUID, models.CRMProvider) ([]models.CRMOwner, error) {
	return r.owners, nil
}
func (r *auditBatchRepo) OwnerForUser(_ context.Context, _ uuid.UUID, _ models.CRMProvider, uid uuid.UUID) (string, error) {
	return r.ownerByUser[uid], nil
}

type auditHealthConn struct {
	config       map[string]any
	conn         *models.IntegrationConnection
	markedStatus models.IntegrationStatus
}

func (c *auditHealthConn) GetConnection(context.Context, uuid.UUID, uuid.UUID) (*models.IntegrationConnection, error) {
	return c.conn, nil
}
func (c *auditHealthConn) ConnectionConfig(context.Context, uuid.UUID, uuid.UUID) (map[string]any, *models.IntegrationConnection, error) {
	return c.config, c.conn, nil
}
func (c *auditHealthConn) MarkConnectionHealth(_ context.Context, _ uuid.UUID, status models.IntegrationStatus, _ models.IntegrationHealth, _ string) {
	c.markedStatus = status
}

type auditRealtime struct {
	calls []string
}

func (r *auditRealtime) PublishCRMSynced(_ context.Context, _ uuid.UUID, objects []string, contactID string) {
	r.calls = append(r.calls, strings.Join(objects, ",")+":"+contactID)
}

func newTestTwentyClient(t *testing.T, handler http.HandlerFunc) *Client {
	t.Helper()
	srv := httptest.NewTLSServer(handler)
	t.Cleanup(srv.Close)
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
	return &Client{rest: rest}
}

func TestApplyPeoplePageTxBatchesContactRecords(t *testing.T) {
	orgID := uuid.New()
	c1 := uuid.New()
	c2 := uuid.New()
	repo := &auditBatchRepo{
		idsByEmail: map[string]uuid.UUID{"a@example.test": c1, "b@example.test": c2},
		batchRecords: map[uuid.UUID]*models.CRMContactRecord{
			c1: {ContactID: c1, OwnerExternalID: "owner-1", LifecycleStage: "SQL", LeadStatus: "OPEN"},
			c2: {ContactID: c2, OwnerExternalID: "owner-2", LifecycleStage: "MQL", LeadStatus: "NEW"},
		},
	}
	p := &Puller{Deps: PullDeps{CRM: repo}}
	people := []Person{
		{ID: uuid.New(), Emails: PersonEmails{PrimaryEmail: "a@example.test"}},
		{ID: uuid.New(), Emails: PersonEmails{PrimaryEmail: "b@example.test"}},
	}
	if err := p.applyPeoplePageTx(context.Background(), nil, orgID, people); err != nil {
		t.Fatalf("applyPeoplePageTx failed: %v", err)
	}
	if repo.batchCalls != 1 || repo.singleCalls != 0 {
		t.Fatalf("expected 1 batch call and 0 single calls, got batch=%d single=%d", repo.batchCalls, repo.singleCalls)
	}
	if len(repo.upsertedRecords) != 2 || repo.upsertedRecords[0].OwnerExternalID != "owner-1" || repo.upsertedRecords[1].LifecycleStage != "MQL" {
		t.Fatalf("expected existing mapped metadata preserved, got %+v", repo.upsertedRecords)
	}
}

func TestRefreshFromWebhookPersonPreservesMappedFields(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	localID := uuid.New()
	extID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
			Config:         models.CRMProviderConfig{For: provider, FieldMap: map[string]string{"lead_status": "warmblyStatus"}},
		},
		idsByEmail: map[string]uuid.UUID{"ada@example.test": localID},
		batchRecords: map[uuid.UUID]*models.CRMContactRecord{
			localID: {ContactID: localID, OwnerExternalID: "owner-keep", LifecycleStage: "SQL", LeadStatus: "OLD"},
		},
	}
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"person":{"id":"`+extID.String()+`","emails":{"primaryEmail":"ada@example.test"},"warmblyStatus":"INTERESTED"}},"errors":[]}`)
	})
	d := New(Deps{Repo: repo})
	d.clients[orgID] = &orgClient{Client: client, connID: connID, credDigest: credentialDigest("", ""), workspaceKey: connID.String(), lastUsed: time.Now()}
	d.d.Connections = &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}}
	target := &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, Generation: 1, State: models.TwentyTargetActive}
	if err := d.refreshFromWebhook(context.Background(), orgID, target, map[string]any{
		"object_type": "person",
		"external_id": extID.String(),
		"event":       "person.updated",
	}); err != nil {
		t.Fatalf("refreshFromWebhook failed: %v", err)
	}
	if len(repo.upsertedRecords) != 1 {
		t.Fatalf("expected 1 upserted record, got %d", len(repo.upsertedRecords))
	}
	got := repo.upsertedRecords[0]
	if got.OwnerExternalID != "owner-keep" || got.LifecycleStage != "SQL" || got.LeadStatus != "INTERESTED" {
		t.Fatalf("unexpected preserved/updated fields: %+v", got)
	}
}

func TestPullAndWebhookHandleDeletedAt(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	personID := uuid.New()
	oppID := uuid.New()
	now := time.Now().UTC()

	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
	}
	p := &Puller{Deps: PullDeps{CRM: repo}}
	if err := p.applyPeoplePageTx(context.Background(), nil, orgID, []Person{{ID: personID, DeletedAt: &now}}); err != nil {
		t.Fatalf("applyPeoplePageTx DeletedAt failed: %v", err)
	}
	if len(repo.deletedRecords) != 1 || repo.deletedRecords[0] != personID.String() {
		t.Fatalf("expected DeleteContactRecord for DeletedAt person, got %+v", repo.deletedRecords)
	}

	set, err := BuildOpportunityMirrorSet(context.Background(), repo, orgID, uuid.New(), map[string]uuid.UUID{"NEW": uuid.New()}, []Opportunity{
		{ID: oppID, Name: "Gone", Stage: "NEW", DeletedAt: &now},
	})
	if err != nil {
		t.Fatalf("BuildOpportunityMirrorSet failed: %v", err)
	}
	if len(set.Deals) != 0 || len(set.DeletedDeals) != 1 || set.DeletedDeals[0] != oppID.String() {
		t.Fatalf("expected DeletedDeals to contain %s, got %+v", oppID, set)
	}
}

func TestHandleWebhookDeleteNotDroppedByPendingRefresh(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	recID := uuid.New().String()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
	}
	svc := New(Deps{Repo: repo})
	if _, err := svc.HandleWebhook(context.Background(), connID, []byte(`{"eventName":"person.updated","objectMetadata":{"nameSingular":"person"},"record":{"id":"`+recID+`"}}`)); err != nil {
		t.Fatalf("HandleWebhook update failed: %v", err)
	}
	if _, err := svc.HandleWebhook(context.Background(), connID, []byte(`{"eventName":"person.deleted","objectMetadata":{"nameSingular":"person"},"record":{"id":"`+recID+`"}}`)); err != nil {
		t.Fatalf("HandleWebhook delete failed: %v", err)
	}
	if len(repo.enqueuedJobs) != 2 {
		t.Fatalf("expected 2 jobs enqueued, got %d", len(repo.enqueuedJobs))
	}
	if repo.enqueuedJobs[0].DedupeKey == repo.enqueuedJobs[1].DedupeKey {
		t.Fatalf("expected distinct dedupe keys for refresh vs delete, both were %q", repo.enqueuedJobs[0].DedupeKey)
	}
}

func TestActiveAndOnEventDuringBlockedTarget(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetBlocked, Generation: 1},
	}
	svc := New(Deps{Repo: repo, Connections: &auditHealthConn{}})
	if !svc.Active(context.Background(), orgID) {
		t.Fatal("expected Service.Active to remain true when provider is twenty and target is blocked")
	}
	svc.OnEvent(context.Background(), orgID, models.WebhookEventCampaignReplyReceived, map[string]any{
		"intent":     string(models.ReplyIntentPositive),
		"contact_id": contactID.String(),
	})
	if len(repo.enqueuedJobs) != 1 {
		t.Fatalf("expected OnEvent to enqueue job while blocked, got %d", len(repo.enqueuedJobs))
	}
	if _, xerr := svc.SyncHealth(context.Background(), orgID); xerr == nil || xerr.Identifier != errTargetUnavailable.Identifier {
		t.Fatalf("expected SyncHealth to return errTargetUnavailable, got %v", xerr)
	}
	if xerr := svc.SyncNow(context.Background(), orgID); xerr == nil || xerr.Identifier != errTargetUnavailable.Identifier {
		t.Fatalf("expected SyncNow to return errTargetUnavailable, got %v", xerr)
	}
	if _, xerr := svc.ContactView(context.Background(), orgID, contactID); xerr == nil || xerr.Identifier != errTargetUnavailable.Identifier {
		t.Fatalf("expected ContactView to return errTargetUnavailable, got %v", xerr)
	}
}

func TestCutoverStartCancelsStaleStagingRun(t *testing.T) {
	orgID := uuid.New()
	oldConn := uuid.New()
	newConn := uuid.New()
	staleID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: models.CRMProviderNative, UpdatedAt: time.Now().UTC()},
		cutoverRun: &models.TwentyCutoverRun{
			ID:           staleID,
			ConnectionID: oldConn,
			Generation:   1,
			State:        models.TwentyCutoverStaging,
		},
	}
	cutover := &CutoverService{Repo: repo}
	run, xerr := cutover.Start(context.Background(), models.TwentySyncScope{
		OrganizationID: orgID,
		ConnectionID:   newConn,
		Generation:     2,
	})
	if xerr != nil {
		t.Fatalf("CutoverService.Start failed: %v", xerr)
	}
	if repo.cancelledRunID != staleID || run == nil || run.ID == staleID {
		t.Fatalf("expected stale run %s cancelled and new run created, cancelled=%s run=%+v", staleID, repo.cancelledRunID, run)
	}
}

func TestPullTaskTargetsArchivesDeletedEdgesOnFullScan(t *testing.T) {
	orgID := uuid.New()
	edge1 := uuid.New()
	taskID := uuid.New()
	personID := uuid.New()
	repo := &auditBatchRepo{}
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"taskTargets":[{"id":"`+edge1.String()+`","taskId":"`+taskID.String()+`","targetPersonId":"`+personID.String()+`"}]},"pageInfo":{"hasNextPage":false},"errors":[]}`)
	})
	p := &Puller{Deps: PullDeps{CRM: repo, Checkpoints: repo}}
	target := &models.TwentyTargetBinding{OrganizationID: orgID, Generation: 3, State: models.TwentyTargetActive}
	if err := p.pullTaskTargets(context.Background(), orgID, target, client); err != nil {
		t.Fatalf("pullTaskTargets failed: %v", err)
	}
	if len(repo.archivedStale) != 1 || len(repo.archivedStale[0]) != 1 || repo.archivedStale[0][0] != edge1 {
		t.Fatalf("expected ArchiveStaleTwentyRelationLinksTx called with [%s], got %+v", edge1, repo.archivedStale)
	}
}

func TestReplyOutcomeMarksAuthError(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	extID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
			Config: models.CRMProviderConfig{
				For:           provider,
				FieldMap:      map[string]string{"lifecycle_stage": "stageField"},
				PositiveReply: models.CRMReplyOutcome{LifecycleStage: "SQL"},
			},
		},
		batchRecords: map[uuid.UUID]*models.CRMContactRecord{
			contactID: {ContactID: contactID, ExternalID: extID.String()},
		},
	}
	conns := &auditHealthConn{
		conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty},
	}
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = io.WriteString(w, `{"messages":["invalid token"]}`)
	})
	authRepo := &replyOutcomeAuthRepo{auditBatchRepo: repo, rec: &models.CRMContactRecord{ContactID: contactID, ExternalID: extID.String()}}
	d := New(Deps{Repo: authRepo, Connections: conns})
	d.clients[orgID] = &orgClient{Client: client, connID: connID, credDigest: credentialDigest("", ""), workspaceKey: connID.String(), lastUsed: time.Now()}
	target := &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, Generation: 1, State: models.TwentyTargetActive}
	err := d.replyOutcome(context.Background(), orgID, target, map[string]any{"contact_id": contactID.String()})
	if err == nil {
		t.Fatal("expected replyOutcome to fail on 401")
	}
	if conns.markedStatus != models.IntegrationStatusReauthRequired {
		t.Fatalf("expected IntegrationStatusReauthRequired, got %q", conns.markedStatus)
	}
}

type replyOutcomeAuthRepo struct {
	*auditBatchRepo
	rec *models.CRMContactRecord
}

func (r *replyOutcomeAuthRepo) GetContactRecord(context.Context, uuid.UUID, uuid.UUID, models.CRMProvider) (*models.CRMContactRecord, error) {
	return r.rec, nil
}

func TestPushDealUpdateAndDecorateParity(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	dealID := uuid.New()
	extDealID := uuid.New()
	unmappedUser := uuid.New()
	contactID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, Origin: "https://twenty.example.test", State: models.TwentyTargetActive},
		linksByLocal: map[uuid.UUID]*models.CRMExternalLink{
			dealID: {
				LocalID:    dealID,
				ExternalID: extDealID.String(),
				Meta:       map[string]any{"owner": "owner-1", "contact_id": contactID.String()},
			},
		},
		owners: []models.CRMOwner{{ExternalID: "owner-1", FirstName: "Ada", LastName: "Lovelace"}},
	}
	rt := &auditRealtime{}
	ext := New(Deps{
		Repo: repo,
		Connections: &auditHealthConn{
			config: map[string]any{"origin": "https://twenty.example.test", "api_key": "secret"},
			conn:   &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty},
		},
		Realtime: rt,
	})

	deal := &models.Deal{ID: dealID, OrganizationID: orgID, Currency: "USD"}
	_, xerr := ext.PushDealUpdate(context.Background(), orgID, deal, &models.UpdateDeal{AssignedTo: &unmappedUser})
	if xerr == nil || xerr.Identifier != "crm_owner_unmapped" {
		t.Fatalf("expected crm_owner_unmapped, got %v", xerr)
	}

	deals := []models.Deal{{ID: dealID}}
	ext.DecorateDeals(context.Background(), orgID, deals)
	if deals[0].External == nil || deals[0].External.OwnerName != "Ada Lovelace" {
		t.Fatalf("expected OwnerName Ada Lovelace on DecorateDeals, got %+v", deals[0].External)
	}

	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"deleteOpportunity":{"id":"`+extDealID.String()+`"}},"errors":[]}`)
	})
	_ = client
}

func TestDecodeMetadataPageAcceptsEmptyErrorsArray(t *testing.T) {
	id := uuid.New()
	wsID := uuid.New()
	raw := []byte(`{"data":[{"id":"` + id.String() + `","workspaceId":"` + wsID.String() + `","nameSingular":"person","namePlural":"people","labelSingular":"Person","labelPlural":"People","isActive":true}],"errors":[]}`)
	page, err := DecodeMetadataPage(raw, "")
	if err != nil {
		t.Fatalf("expected empty errors array to succeed, got %v", err)
	}
	if len(page.Data) != 1 || page.Data[0].ID != id {
		t.Fatalf("unexpected decoded metadata page: %+v", page)
	}

	bad := []byte(`{"data":[],"errors":[{"message":"boom"}]}`)
	if _, err := DecodeMetadataPage(bad, ""); err == nil {
		t.Fatal("expected non-empty errors array to fail")
	}
}

func TestDefaultCRMProviderConfigForTwenty(t *testing.T) {
	cfg := models.DefaultCRMProviderConfigFor(models.CRMProviderTwenty)
	if cfg.For != models.CRMProviderTwenty {
		t.Fatalf("expected For=twenty, got %q", cfg.For)
	}
	if cfg.Activity.Sent || cfg.Activity.Replies || cfg.Activity.Bounces || cfg.Activity.Unsubscribes || cfg.Activity.Meetings {
		t.Fatalf("expected Twenty default activity toggles all false, got %+v", cfg.Activity)
	}
	if cfg.CreateCompanies {
		t.Fatal("expected CreateCompanies=false for Twenty")
	}
	if cfg.FieldMap["first_name"] != "firstName" || cfg.FieldMap["last_name"] != "lastName" || cfg.FieldMap["phone"] != "primaryPhoneNumber" {
		t.Fatalf("unexpected Twenty FieldMap: %+v", cfg.FieldMap)
	}
}

func TestApplyMirrorSetUsesTxForDeletes(t *testing.T) {
	orgID := uuid.New()
	repo := &auditBatchRepo{}
	set := &MirrorWriteSet{
		DeletedContacts:  []string{"p-1"},
		DeletedCompanies: []string{"co-1"},
		DeletedDeals:     []string{"d-1"},
		DeletedTasks:     []string{"t-1"},
		DeletedNotes:     []string{"n-1"},
	}
	if err := ApplyMirrorSet(context.Background(), nil, repo, orgID, set); err != nil {
		t.Fatalf("ApplyMirrorSet failed: %v", err)
	}
	if len(repo.deletedRecords) != 1 || repo.deletedRecords[0] != "p-1" {
		t.Fatalf("expected DeleteContactRecordTx for p-1, got %+v", repo.deletedRecords)
	}
	if len(repo.deletedMirrored) != 4 {
		t.Fatalf("expected 4 DeleteMirroredTx calls, got %+v", repo.deletedMirrored)
	}
}

func TestUpdateContactRecordRejectsUnmappedOwner(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	extID := uuid.New()
	repo := &updateContactRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
			Config:         models.DefaultCRMProviderConfigFor(models.CRMProviderTwenty),
		},
		target: &models.TwentyTargetBinding{
			OrganizationID: orgID,
			ConnectionID:   &connID,
			Origin:         "https://twenty.example.test",
			State:          models.TwentyTargetActive,
			Generation:     1,
		},
		rec: &models.CRMContactRecord{
			OrganizationID:  orgID,
			ContactID:       contactID,
			Provider:        provider,
			ExternalID:      extID.String(),
			OwnerExternalID: "existing-owner",
		},
	}
	svc := New(Deps{
		Repo: repo,
		Connections: &auditHealthConn{
			config: map[string]any{"origin": "https://twenty.example.test", "api_key": "secret"},
			conn:   &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty, Status: models.IntegrationStatusConnected},
		},
	})
	owner := "new-owner"
	_, xerr := svc.UpdateContactRecord(context.Background(), orgID, contactID, &models.UpdateCRMContact{OwnerExternalID: &owner})
	if xerr == nil || xerr.Code != 400 {
		t.Fatalf("expected 400 BadRequest for unmapped owner, got %v", xerr)
	}
}

func TestDrainerRefreshCompanyAndDelete(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	coID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
		},
		target: &models.TwentyTargetBinding{
			OrganizationID: orgID,
			ConnectionID:   &connID,
			Origin:         "https://twenty.example.test",
			State:          models.TwentyTargetActive,
			Generation:     1,
		},
	}
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		_, _ = io.WriteString(w, `{"errors":[{"message":"not found"}]}`)
	})
	d := New(Deps{
		Repo:        repo,
		Connections: &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
		Realtime:    &auditRealtime{},
	})
	d.clients[orgID] = &orgClient{Client: client, connID: connID, credDigest: credentialDigest("", ""), workspaceKey: connID.String(), lastUsed: time.Now()}
	if err := d.refreshFromWebhook(context.Background(), orgID, repo.target, map[string]any{
		"object_type": kindCompany,
		"external_id": coID.String(),
		"event":       "company.deleted",
	}); err != nil {
		t.Fatalf("company.deleted failed: %v", err)
	}
	if err := d.refreshFromWebhook(context.Background(), orgID, repo.target, map[string]any{
		"object_type": kindCompany,
		"external_id": coID.String(),
		"event":       "company.updated",
	}); err != nil {
		t.Fatalf("company.updated 404 failed: %v", err)
	}
	if len(repo.deletedMirrored) != 2 || repo.deletedMirrored[0] != "company:"+coID.String() {
		t.Fatalf("expected 2 company DeleteMirrored calls, got %+v", repo.deletedMirrored)
	}
}

type taskAndDeleteRepo struct {
	*auditBatchRepo
	relationLinks []*models.TwentyRelationLink
	deletedLinks  []string
}

func (r *taskAndDeleteRepo) PrepareTwentyOperation(_ context.Context, orgID uuid.UUID, generation, revision int64, kind string, localID uuid.UUID) (*models.TwentyOperation, error) {
	return &models.TwentyOperation{
		ID:               uuid.New(),
		OrganizationID:   orgID,
		Generation:       generation,
		ConfigurationRev: revision,
		ObjectKind:       kind,
		LocalOperationID: localID,
		State:            models.TwentyOperationPrepared,
	}, nil
}

func (r *taskAndDeleteRepo) AdvanceTwentyOperation(context.Context, uuid.UUID, uuid.UUID, int64, int64, models.TwentyOperationState, models.TwentyOperationState, *uuid.UUID, string, string) (bool, error) {
	return true, nil
}

func (r *taskAndDeleteRepo) ClaimTwentyOperation(context.Context, uuid.UUID, uuid.UUID, time.Duration) (bool, error) {
	return true, nil
}

func (r *taskAndDeleteRepo) ReleaseTwentyOperationClaim(context.Context, uuid.UUID, uuid.UUID) error {
	return nil
}

func (r *taskAndDeleteRepo) FindLatestTwentyOperation(context.Context, uuid.UUID, string, uuid.UUID) (*models.TwentyOperation, error) {
	return nil, nil
}

func (r *taskAndDeleteRepo) UpsertLink(context.Context, *models.CRMExternalLink) error {
	return nil
}

func (r *taskAndDeleteRepo) DeleteLinkByLocal(_ context.Context, _ uuid.UUID, _ models.CRMProvider, objectType string, localID uuid.UUID) error {
	r.deletedLinks = append(r.deletedLinks, objectType+":"+localID.String())
	return nil
}

func (r *taskAndDeleteRepo) ListTwentyRelationLinks(context.Context, uuid.UUID, int64, string, uuid.UUID) ([]models.TwentyRelationLink, error) {
	return nil, nil
}

func (r *taskAndDeleteRepo) UpsertTwentyRelationLink(_ context.Context, rl *models.TwentyRelationLink) error {
	r.relationLinks = append(r.relationLinks, rl)
	return nil
}

func TestPushTaskCreateLinksBothContactAndDealAndDeletesRemoveLinks(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	dealID := uuid.New()
	taskID := uuid.New()
	noteID := uuid.New()
	personExtID := uuid.New()
	dealExtID := uuid.New()
	taskExtID := uuid.New()
	noteExtID := uuid.New()

	var targetBodies []map[string]any
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/rest/tasks"):
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			id := taskExtID.String()
			if reqID, _ := body["id"].(string); reqID != "" {
				id = reqID
			}
			_, _ = io.WriteString(w, `{"data":{"createTask":{"id":"`+id+`","title":"Follow up"}},"errors":[]}`)
		case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/rest/taskTargets"):
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			targetBodies = append(targetBodies, body)
			_, _ = io.WriteString(w, `{"data":{"createTaskTarget":{"id":"`+uuid.NewString()+`","taskId":"`+taskExtID.String()+`","targetPersonId":"`+personExtID.String()+`"}},"errors":[]}`)
		case r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/rest/opportunities/"):
			_, _ = io.WriteString(w, `{"data":{"deleteOpportunity":{"id":"`+dealExtID.String()+`"}},"errors":[]}`)
		case r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/rest/tasks/"):
			_, _ = io.WriteString(w, `{"data":{"deleteTask":{"id":"`+taskExtID.String()+`"}},"errors":[]}`)
		case r.Method == http.MethodDelete && strings.Contains(r.URL.Path, "/rest/notes/"):
			_, _ = io.WriteString(w, `{"data":{"deleteNote":{"id":"`+noteExtID.String()+`"}},"errors":[]}`)
		default:
			t.Fatalf("unexpected request: %s %s", r.Method, r.URL.Path)
		}
	})

	repo := &taskAndDeleteRepo{
		auditBatchRepo: &auditBatchRepo{
			settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
			target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
			linksByLocal: map[uuid.UUID]*models.CRMExternalLink{
				contactID: {LocalID: contactID, ExternalID: personExtID.String()},
				dealID:    {LocalID: dealID, ExternalID: dealExtID.String()},
				taskID:    {LocalID: taskID, ExternalID: taskExtID.String()},
				noteID:    {LocalID: noteID, ExternalID: noteExtID.String()},
			},
		},
	}
	svc := New(Deps{
		Repo:        repo,
		Connections: &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
		Realtime:    &auditRealtime{},
	})
	svc.clients[orgID] = &orgClient{Client: client, connID: connID, credDigest: credentialDigest("", ""), workspaceKey: connID.String(), lastUsed: time.Now()}

	if xerr := svc.PushTaskCreate(context.Background(), orgID, &models.CRMTask{
		ID:        taskID,
		Title:     "Follow up",
		ContactID: &contactID,
		DealID:    &dealID,
	}); xerr != nil {
		t.Fatalf("PushTaskCreate failed: %v", xerr)
	}
	if len(targetBodies) != 2 || len(repo.relationLinks) != 2 {
		t.Fatalf("expected 2 taskTarget links (person + opportunity), got bodies=%d links=%d", len(targetBodies), len(repo.relationLinks))
	}

	if xerr := svc.PushDealDelete(context.Background(), orgID, dealID); xerr != nil {
		t.Fatalf("PushDealDelete failed: %v", xerr)
	}
	if xerr := svc.PushTasksDelete(context.Background(), orgID, []uuid.UUID{taskID}); xerr != nil {
		t.Fatalf("PushTasksDelete failed: %v", xerr)
	}
	if xerr := svc.PushNoteDelete(context.Background(), orgID, noteID); xerr != nil {
		t.Fatalf("PushNoteDelete failed: %v", xerr)
	}
	if len(repo.deletedLinks) != 3 {
		t.Fatalf("expected 3 DeleteLinkByLocal calls, got %+v", repo.deletedLinks)
	}
}

func TestApplyMappedPersonFieldsExtractsOptedOutAndCompany(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	companyID := uuid.New()
	rec := &models.CRMContactRecord{
		OrganizationID: orgID,
		ContactID:      contactID,
		Provider:       provider,
		ExternalID:     uuid.NewString(),
		CompanyName:    "Acme Corp",
		CompanyDomain:  "acme.test",
	}
	settings := &repository.CRMSettingsRow{
		OrganizationID: orgID,
		Provider:       provider,
		ConnectionID:   &connID,
		Config: models.CRMProviderConfig{
			For:      provider,
			FieldMap: map[string]string{"opted_out": "emailOptOut"},
		},
	}
	person := Person{
		ID:        uuid.New(),
		CompanyID: &companyID,
		RawFields: map[string]any{"emailOptOut": true},
	}
	applyMappedPersonFields(rec, settings, person)
	if !rec.OptedOut || rec.CompanyExternalID != companyID.String() {
		t.Fatalf("expected OptedOut=true and CompanyExternalID=%s, got optedOut=%v company=%q", companyID, rec.OptedOut, rec.CompanyExternalID)
	}

	repo := &updateContactRepo{
		settings: settings,
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
		rec:      rec,
	}
	svc := New(Deps{
		Repo:        repo,
		Connections: &updateContactConns{origin: "https://crm.example.test", conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
	})
	view, xerr := svc.ContactView(context.Background(), orgID, contactID)
	if xerr != nil {
		t.Fatalf("ContactView failed: %v", xerr)
	}
	if !view.OptedOut || view.Company == nil || view.Company.Name != "Acme Corp" || view.Company.ExternalID != companyID.String() {
		t.Fatalf("expected OptedOut and Company in ContactView, got %+v", view)
	}
}

func TestSecondaryPullErrorsOnStalledCursor(t *testing.T) {
	orgID := uuid.New()
	repo := &pullOppRepo{pipelineID: uuid.New()}
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"companies":[{"id":"`+uuid.NewString()+`","name":"Acme"}]},"pageInfo":{"hasNextPage":true,"endCursor":""},"errors":[]}`)
	})
	p := &Puller{Deps: PullDeps{CRM: repo, Checkpoints: repo}}
	target := &models.TwentyTargetBinding{OrganizationID: orgID, Generation: 1, ConfigurationRevision: 1, State: models.TwentyTargetActive}
	if err := p.pullCompanies(context.Background(), orgID, target, client); err == nil {
		t.Fatal("expected pullCompanies to error on empty EndCursor with hasNextPage=true")
	}
}

func TestSkipOtherOwnersFiltersWhenZeroOwnersMapped(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":{"people":[{"id":"`+uuid.NewString()+`","emails":{"primaryEmail":"owned@example.test"},"owner":"ext-owner-1"},{"id":"`+uuid.NewString()+`","emails":{"primaryEmail":"unowned@example.test"}}]},"pageInfo":{"hasNextPage":false},"errors":[]}`)
	})
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			ConnectionID:   &connID,
			Config: models.CRMProviderConfig{
				For:      provider,
				FieldMap: map[string]string{"owner": "owner"},
				Guards:   models.CRMEnrollmentGuards{SkipOtherOwners: true},
			},
		},
		target: &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
	}
	svc := New(Deps{
		Repo:        repo,
		Connections: &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
	})
	svc.clients[orgID] = &orgClient{Client: client, connID: connID, credDigest: credentialDigest("", ""), workspaceKey: connID.String(), lastUsed: time.Now()}

	preview, xerr := svc.PreviewImport(context.Background(), orgID, &models.CRMImportRequest{ListID: allPeopleListID, ApplyGuards: true})
	if xerr != nil {
		t.Fatalf("PreviewImport failed: %v", xerr)
	}
	if preview.Included != 1 {
		t.Fatalf("expected 1 included (unowned only) when 0 owners mapped, got %d (skipped=%+v)", preview.Included, preview.Skipped)
	}
}

type errGetSettingsRepo struct {
	repository.CRMProviderRepository
	err error
}

func (r *errGetSettingsRepo) GetSettings(context.Context, uuid.UUID) (*repository.CRMSettingsRow, error) {
	return nil, r.err
}

func TestActiveCheckedPropagatesRepoError(t *testing.T) {
	svc := New(Deps{Repo: &errGetSettingsRepo{err: errors.New("db unavailable")}})
	active, err := svc.ActiveChecked(context.Background(), uuid.New())
	if err == nil || active {
		t.Fatalf("expected ActiveChecked to return (false, err), got (%v, %v)", active, err)
	}
}

func TestApplyMappedPersonFieldsHonorsPushDirection(t *testing.T) {
	settings := &repository.CRMSettingsRow{
		Config: models.CRMProviderConfig{
			FieldMap: map[string]string{
				"owner":           "warmblyOwner",
				"lifecycle_stage": "warmblyStage",
				"lead_status":     "warmblyStatus",
				"opted_out":       "warmblyOptOut",
			},
			FieldDirection: map[string]string{
				"owner":           models.CRMFieldPush,
				"lifecycle_stage": models.CRMFieldPush,
				"lead_status":     models.CRMFieldPull,
				"opted_out":       models.CRMFieldPush,
			},
		},
	}
	rec := &models.CRMContactRecord{
		OwnerExternalID: "keep-owner",
		LifecycleStage:  "keep-stage",
		LeadStatus:      "old-status",
		OptedOut:        false,
	}
	applyMappedPersonFields(rec, settings, Person{
		RawFields: map[string]any{
			"warmblyOwner":  "remote-owner",
			"warmblyStage":  "remote-stage",
			"warmblyStatus": "new-status",
			"warmblyOptOut": true,
		},
	})
	if rec.OwnerExternalID != "keep-owner" || rec.LifecycleStage != "keep-stage" || rec.OptedOut {
		t.Fatalf("expected push-only fields preserved, got %+v", rec)
	}
	if rec.LeadStatus != "new-status" {
		t.Fatalf("expected pull-enabled lead_status updated, got %q", rec.LeadStatus)
	}
}

type holdJobRepo struct {
	repository.CRMProviderRepository
	settings *repository.CRMSettingsRow
	err      error
}

func (r *holdJobRepo) GetSettings(context.Context, uuid.UUID) (*repository.CRMSettingsRow, error) {
	return r.settings, r.err
}

type holdFake struct {
	calls int
}

func (h *holdFake) HoldLeadEverywhere(context.Context, uuid.UUID, *time.Time, string, string) ([]uuid.UUID, error) {
	h.calls++
	return nil, nil
}

func TestHoldLeadDealCreatedRespectsExitRule(t *testing.T) {
	orgID := uuid.New()
	cid := uuid.New()
	holds := &holdFake{}

	// Disabled DealCreated skips hold.
	repo := &holdJobRepo{settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, Config: models.CRMProviderConfig{ExitRules: models.CRMExitRules{DealCreated: false}}}}
	svc := New(Deps{Repo: repo, Holds: holds})
	if err := svc.execute(context.Background(), &models.CRMSyncJob{OrganizationID: orgID, Kind: "hold_lead_deal_created", Payload: map[string]any{"contact_id": cid.String()}}, &models.TwentyTargetBinding{}); err != nil {
		t.Fatalf("expected nil when DealCreated disabled, got %v", err)
	}
	if holds.calls != 0 {
		t.Fatalf("expected 0 holds when DealCreated disabled, got %d", holds.calls)
	}

	// Settings read error retries.
	repo.err = errors.New("db error")
	if err := svc.execute(context.Background(), &models.CRMSyncJob{OrganizationID: orgID, Kind: "hold_lead_deal_created", Payload: map[string]any{"contact_id": cid.String()}}, &models.TwentyTargetBinding{}); err == nil {
		t.Fatal("expected error when GetSettings fails")
	}
}

type errRelationMirrorRepo struct {
	repository.CRMProviderRepository
	err error
}

func (r *errRelationMirrorRepo) ListTwentyRelationLinks(context.Context, uuid.UUID, int64, string, uuid.UUID) ([]models.TwentyRelationLink, error) {
	return nil, r.err
}

func TestBuildNoteMirrorSetPropagatesLookupError(t *testing.T) {
	repo := &errRelationMirrorRepo{err: errors.New("relation lookup failed")}
	_, err := BuildNoteMirrorSet(context.Background(), repo, repo, uuid.New(), 1, uuid.New(), []Note{{ID: uuid.New(), Title: "Hello"}})
	if err == nil {
		t.Fatal("expected BuildNoteMirrorSet to propagate ListTwentyRelationLinks error")
	}
}

func TestResolveMissingLinkBeforeDeleteContentionReturnsSyncPending(t *testing.T) {
	orgID := uuid.New()
	localID := uuid.New()
	opID := uuid.New()
	repo := &taskAndDeleteRepo{
		auditBatchRepo: &auditBatchRepo{},
	}
	op := &models.TwentyOperation{
		ID:               opID,
		OrganizationID:   orgID,
		Generation:       1,
		ConfigurationRev: 1,
		ObjectKind:       kindOpportunity,
		LocalOperationID: localID,
		State:            models.TwentyOperationDispatchedUnknown,
	}
	svc := New(Deps{Repo: &contentionDeleteRepo{taskAndDeleteRepo: repo, op: op}})
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		t.Error("should not query Twenty when claim is contended")
		http.Error(w, "unexpected request", http.StatusInternalServerError)
	})
	link, xerr := svc.resolveMissingLinkBeforeDelete(context.Background(), client, &models.TwentyTargetBinding{Generation: 1}, orgID, kindOpportunity, models.CRMObjectDeal, localID)
	if link != nil || xerr == nil || xerr.Identifier != "crm_sync_pending" {
		t.Fatalf("expected crm_sync_pending on claim contention, got link=%+v err=%v", link, xerr)
	}
}

type contentionDeleteRepo struct {
	*taskAndDeleteRepo
	op *models.TwentyOperation
}

func (r *contentionDeleteRepo) FindLatestTwentyOperation(context.Context, uuid.UUID, string, uuid.UUID) (*models.TwentyOperation, error) {
	return r.op, nil
}

func (r *contentionDeleteRepo) ClaimTwentyOperation(context.Context, uuid.UUID, uuid.UUID, time.Duration) (bool, error) {
	return false, nil
}

type countingConn struct {
	*auditHealthConn
	configCalls int
}

func (c *countingConn) ConnectionConfig(ctx context.Context, orgID, id uuid.UUID) (map[string]any, *models.IntegrationConnection, error) {
	c.configCalls++
	return c.auditHealthConn.ConnectionConfig(ctx, orgID, id)
}

func TestLeftSkipsWebhookDeleteWhenReactivated(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 2},
	}
	conns := &countingConn{auditHealthConn: &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}}}
	svc := New(Deps{
		Repo:        repo,
		Connections: conns,
		PublicURL:   "https://app.example.test",
	})
	svc.Left(context.Background(), orgID, connID)
	if conns.configCalls != 0 {
		t.Fatalf("expected Left not to request ConnectionConfig when reactivated, got %d calls", conns.configCalls)
	}
}

func TestCutoverStartSupersedesInterruptedPublishingRun(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	pubID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: models.CRMProviderNative, UpdatedAt: time.Now().UTC()},
		cutoverRun: &models.TwentyCutoverRun{
			ID:           pubID,
			ConnectionID: connID,
			Generation:   1,
			State:        models.TwentyCutoverPublishing,
		},
	}
	cutover := &CutoverService{Repo: repo}
	run, xerr := cutover.Start(context.Background(), models.TwentySyncScope{OrganizationID: orgID, ConnectionID: connID, Generation: 1})
	if xerr != nil || run == nil || run.ID == pubID {
		t.Fatalf("expected interrupted publishing run to be superseded, got run=%+v err=%v", run, xerr)
	}
	if repo.cancelledRunID != pubID {
		t.Fatalf("expected publishing run %s cancelled, got %s", pubID, repo.cancelledRunID)
	}
}

func TestBuildPeopleMirrorSetPreservesOptedOutWhenPushOnly(t *testing.T) {
	orgID := uuid.New()
	contactID := uuid.New()
	extID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{
			OrganizationID: orgID,
			Provider:       provider,
			Config: models.CRMProviderConfig{
				FieldMap:       map[string]string{"opted_out": "warmblyOptOut"},
				FieldDirection: map[string]string{"opted_out": models.CRMFieldPush},
			},
		},
		idsByEmail: map[string]uuid.UUID{
			"ada@example.test": contactID,
		},
		batchRecords: map[uuid.UUID]*models.CRMContactRecord{
			contactID: {
				OrganizationID: orgID,
				ContactID:      contactID,
				Provider:       provider,
				ExternalID:     extID.String(),
				OptedOut:       true,
			},
		},
	}
	set, err := BuildPeopleMirrorSet(context.Background(), repo, orgID, []Person{{
		ID:        extID,
		Emails:    PersonEmails{PrimaryEmail: "ada@example.test"},
		RawFields: map[string]any{"warmblyOptOut": false},
	}})
	if err != nil {
		t.Fatalf("BuildPeopleMirrorSet failed: %v", err)
	}
	if len(set.Contacts) != 1 || !set.Contacts[0].OptedOut {
		t.Fatalf("expected existing OptedOut=true preserved on push-only field, got %+v", set.Contacts)
	}
}

type errContactLinkRepo struct {
	*taskAndDeleteRepo
	contactID uuid.UUID
}

func (r *errContactLinkRepo) GetLinkByLocal(ctx context.Context, orgID uuid.UUID, prov models.CRMProvider, objectType string, localID uuid.UUID) (*models.CRMExternalLink, error) {
	if objectType == kindContact && localID == r.contactID {
		return nil, errors.New("db error")
	}
	return r.taskAndDeleteRepo.GetLinkByLocal(ctx, orgID, prov, objectType, localID)
}

func TestPushDealUpdatePropagatesContactLinkLookupError(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	dealID := uuid.New()
	contactID := uuid.New()
	extDealID := uuid.New()
	repo := &errContactLinkRepo{
		taskAndDeleteRepo: &taskAndDeleteRepo{
			auditBatchRepo: &auditBatchRepo{
				settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
				target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
				linksByLocal: map[uuid.UUID]*models.CRMExternalLink{
					dealID: {OrganizationID: orgID, Provider: provider, ObjectType: models.CRMObjectDeal, LocalID: dealID, ExternalID: extDealID.String()},
				},
			},
		},
		contactID: contactID,
	}
	svc := New(Deps{
		Repo:        repo,
		Connections: &updateContactConns{origin: "https://crm.example.test", conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
	})
	_, xerr := svc.PushDealUpdate(context.Background(), orgID, &models.Deal{ID: dealID, Status: models.DealStatusOpen}, &models.UpdateDeal{ContactID: &contactID})
	if xerr == nil || xerr.Code != errx.Internal {
		t.Fatalf("expected internal error on contact link lookup failure, got %v", xerr)
	}
}

type orgLookupRepo struct {
	*auditBatchRepo
	orgID uuid.UUID
}

func (r *orgLookupRepo) OrgForConnection(context.Context, models.CRMProvider, uuid.UUID) (uuid.UUID, error) {
	return r.orgID, nil
}

func TestPerConnectionWebhookSecretVerifyAndEnsure(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	secret := "whsec_per_connection_test_secret_1234"
	repo := &orgLookupRepo{
		auditBatchRepo: &auditBatchRepo{
			settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
			target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
		},
		orgID: orgID,
	}
	conns := &auditHealthConn{
		config: map[string]any{"origin": "https://crm.example.test", "api_key": "k", "webhook_secret": secret},
		conn:   &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty},
	}
	svc := New(Deps{
		Repo:        repo,
		Connections: conns,
		PublicURL:   "https://app.example.test",
	})

	ts := strconv.FormatInt(time.Now().UnixMilli(), 10)
	body := []byte(`{"eventName":"person.updated","record":{"id":"123"}}`)
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(ts + ":" + string(body)))
	sig := hex.EncodeToString(mac.Sum(nil))

	if !svc.VerifyWebhook(context.Background(), connID, ts, sig, "nonce-1", body) {
		t.Fatal("expected VerifyWebhook to accept signature matching per-connection webhook_secret")
	}

	conns.config["webhook_secret"] = ""
	if svc.VerifyWebhook(context.Background(), connID, ts, sig, "nonce-2", body) {
		t.Fatal("expected VerifyWebhook to fail closed when per-connection webhook_secret is empty")
	}

	var createdSecret string
	conns.config["webhook_secret"] = secret
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && strings.Contains(r.URL.Path, "webhooks"):
			_, _ = io.WriteString(w, `{"data":[]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/metadata":
			_, _ = io.WriteString(w, `{"data":{"getRoles":[{"id":"`+uuid.NewString()+`","label":"Admin"}]}}`)
		case r.Method == http.MethodPost && strings.Contains(r.URL.Path, "webhooks"):
			raw, _ := io.ReadAll(r.Body)
			var payload WebhookCreate
			_ = json.Unmarshal(raw, &payload)
			createdSecret = payload.Secret
			_, _ = io.WriteString(w, `{"data":{"id":"`+uuid.NewString()+`","targetUrl":"`+payload.TargetURL+`"}}`)
		default:
			_, _ = io.WriteString(w, `{"data":[]}`)
		}
	})
	svc.EnsureWebhooks(context.Background(), orgID, connID, client)
	if createdSecret != secret {
		t.Fatalf("expected EnsureWebhooks to register per-connection secret %q, got %q", secret, createdSecret)
	}
}

type reactivateMidListRepo struct {
	*auditBatchRepo
	calls      int
	reactivate bool
}

func (r *reactivateMidListRepo) GetSettings(ctx context.Context, orgID uuid.UUID) (*repository.CRMSettingsRow, error) {
	r.calls++
	if r.calls >= 2 && r.reactivate {
		return &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: r.auditBatchRepo.target.ConnectionID}, nil
	}
	return r.auditBatchRepo.GetSettings(ctx, orgID)
}

func TestLeftReChecksAuthorityBeforeDeleteWebhook(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	hookID := uuid.New()
	listCalls := 0
	deleted := false

	repo := &reactivateMidListRepo{
		auditBatchRepo: &auditBatchRepo{
			settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: models.CRMProviderNative},
			target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 2},
		},
	}
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && strings.Contains(r.URL.Path, "webhooks"):
			listCalls++
			repo.reactivate = true
			_, _ = io.WriteString(w, `{"data":[{"id":"`+hookID.String()+`","targetUrl":"https://app.example.test`+WebhookPath+connID.String()+`"}]}`)
		case r.Method == http.MethodDelete:
			deleted = true
			w.WriteHeader(http.StatusOK)
		default:
			_, _ = io.WriteString(w, `{"data":[]}`)
		}
	})
	svc := New(Deps{
		Repo: repo,
		Connections: &auditHealthConn{
			config: map[string]any{"origin": "https://crm.example.test", "api_key": "secret"},
			conn:   &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty},
		},
		PublicURL: "https://app.example.test",
	})
	svc.testClient = client
	svc.Left(context.Background(), orgID, connID)
	if listCalls != 1 {
		t.Fatalf("expected Left to call ListWebhooks once, got %d", listCalls)
	}
	if deleted {
		t.Fatal("expected Left not to call DeleteWebhook after connection was reactivated mid-list")
	}
}

type connOrgRepo struct {
	*auditBatchRepo
	connOrg uuid.UUID
}

func (r *connOrgRepo) ConnectionOrgByID(context.Context, models.IntegrationProvider, uuid.UUID) (uuid.UUID, error) {
	return r.connOrg, nil
}

func (r *connOrgRepo) OrgForConnection(context.Context, models.CRMProvider, uuid.UUID) (uuid.UUID, error) {
	if r.settings != nil && r.settings.Provider == provider {
		return r.settings.OrganizationID, nil
	}
	return uuid.Nil, nil
}

func TestVerifyWebhookWorksAfterSwitchToNativeAndHandleReturns410(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	secret := "whsec_retired_conn_secret"

	repo := &connOrgRepo{
		auditBatchRepo: &auditBatchRepo{
			settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: models.CRMProviderNative},
		},
		connOrg: orgID,
	}
	conns := &auditHealthConn{
		config: map[string]any{"origin": "https://crm.example.test", "api_key": "k", "webhook_secret": secret},
		conn:   &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty},
	}
	svc := New(Deps{Repo: repo, Connections: conns})

	body := []byte(`{"eventName":"person.updated","objectMetadata":{"nameSingular":"person"},"record":{"id":"` + uuid.NewString() + `"}}`)
	ts := strconv.FormatInt(time.Now().UnixMilli(), 10)
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(ts + ":" + string(body)))
	sig := hex.EncodeToString(mac.Sum(nil))

	if !svc.VerifyWebhook(context.Background(), connID, ts, sig, "nonce-410", body) {
		t.Fatal("expected VerifyWebhook to verify signature using ConnectionOrgByID even after switching to native")
	}
	live, err := svc.HandleWebhook(context.Background(), connID, body)
	if err != nil || live {
		t.Fatalf("expected HandleWebhook to return live=false (410 Gone) after switch to native, got live=%v err=%v", live, err)
	}
}

func TestEnsureWebhooksForcedRotationReplacesHookWhenSecretOmitted(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	hookID := uuid.New()
	newSecret := "whsec_rotated_secret_value"
	deleted := false
	createdSecret := ""

	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
	}
	conns := &auditHealthConn{
		config: map[string]any{"origin": "https://crm.example.test", "api_key": "k", "webhook_secret": newSecret},
		conn:   &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty},
	}
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && strings.Contains(r.URL.Path, "webhooks"):
			// Twenty GET /metadata/webhooks omits secret
			_, _ = io.WriteString(w, `{"data":[{"id":"`+hookID.String()+`","targetUrl":"https://app.example.test`+WebhookPath+connID.String()+`"}]}`)
		case r.Method == http.MethodPost && r.URL.Path == "/metadata":
			_, _ = io.WriteString(w, `{"data":{"getRoles":[{"id":"`+uuid.NewString()+`","label":"Admin"}]}}`)
		case r.Method == http.MethodPatch && strings.Contains(r.URL.Path, hookID.String()):
			raw, _ := io.ReadAll(r.Body)
			var payload WebhookCreate
			_ = json.Unmarshal(raw, &payload)
			createdSecret = payload.Secret
			_, _ = io.WriteString(w, `{"data":{"id":"`+hookID.String()+`","targetUrl":"`+payload.TargetURL+`"}}`)
		case r.Method == http.MethodDelete && strings.Contains(r.URL.Path, hookID.String()):
			deleted = true
			_, _ = io.WriteString(w, `{"data":{"id":"`+hookID.String()+`"}}`)
		case r.Method == http.MethodPost && strings.Contains(r.URL.Path, "webhooks"):
			raw, _ := io.ReadAll(r.Body)
			var payload WebhookCreate
			_ = json.Unmarshal(raw, &payload)
			createdSecret = payload.Secret
			_, _ = io.WriteString(w, `{"data":{"id":"`+uuid.NewString()+`","targetUrl":"`+payload.TargetURL+`"}}`)
		default:
			_, _ = io.WriteString(w, `{"data":[]}`)
		}
	})
	svc := New(Deps{Repo: repo, Connections: conns, PublicURL: "https://app.example.test"})
	svc.testClient = client
	if err := svc.EnsureWebhooksForOrgSync(context.Background(), orgID, connID, true); err != nil {
		t.Fatalf("EnsureWebhooksForOrgSync failed: %v", err)
	}
	if deleted || createdSecret != newSecret {
		t.Fatalf("expected forced rotation to PATCH existing hook in place (deleted=%v) with secret %q (got %q)", deleted, newSecret, createdSecret)
	}
}

type errEnqueueRepo struct {
	*dealReconcileRepo
}

func (r *errEnqueueRepo) EnqueueJob(context.Context, *models.CRMSyncJob) error {
	return errors.New("enqueue unavailable")
}

func TestPushEnqueueReconcileFailureDoesNotReturnSyncPending(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	stageID := uuid.New()

	repo := &errEnqueueRepo{
		dealReconcileRepo: &dealReconcileRepo{
			settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
			target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1, ConfigurationRevision: 1},
		},
	}
	conns := &updateContactConns{origin: "https://crm.example.test", conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}}
	svc := New(Deps{Repo: repo, Connections: conns})

	xerr := svc.PushDealCreate(context.Background(), orgID, &models.Deal{ID: uuid.New(), Name: "Test", StageID: stageID})
	if xerr == nil || xerr.Identifier == "crm_sync_pending" || xerr.Code != errx.ServiceUnavailable {
		t.Fatalf("expected ServiceUnavailable (not crm_sync_pending) when EnqueueJob fails, got %+v", xerr)
	}
}

func TestPushDealAndTaskCreatePropagateRepoErrors(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	ownerID := uuid.New()

	stageID := uuid.New()
	repo := &errContactLinkRepo{
		taskAndDeleteRepo: &taskAndDeleteRepo{
			auditBatchRepo: &auditBatchRepo{
				settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
				target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
				linksByLocal: map[uuid.UUID]*models.CRMExternalLink{
					stageID: {OrganizationID: orgID, Provider: provider, ObjectType: models.CRMObjectStage, LocalID: stageID, ExternalID: "NEW"},
				},
			},
		},
		contactID: contactID,
	}
	svc := New(Deps{
		Repo:        repo,
		Connections: &updateContactConns{origin: "https://crm.example.test", conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
	})
	if xerr := svc.PushDealCreate(context.Background(), orgID, &models.Deal{ID: uuid.New(), StageID: stageID, ContactID: &contactID}); xerr == nil || xerr.Code != errx.ServiceUnavailable {
		t.Fatalf("expected ServiceUnavailable from PushDealCreate on GetLinkByLocal error, got %v", xerr)
	}

	errOwnerRepo := &errOwnerLookupRepo{auditBatchRepo: repo.auditBatchRepo}
	svcOwner := New(Deps{
		Repo:        errOwnerRepo,
		Connections: &updateContactConns{origin: "https://crm.example.test", conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
	})
	if xerr := svcOwner.PushTaskCreate(context.Background(), orgID, &models.CRMTask{ID: uuid.New(), Title: "Call", AssignedTo: &ownerID}); xerr == nil || xerr.Code != errx.ServiceUnavailable {
		t.Fatalf("expected ServiceUnavailable from PushTaskCreate on OwnerForUser error, got %v", xerr)
	}
}

type errOwnerLookupRepo struct {
	*auditBatchRepo
}

func (r *errOwnerLookupRepo) OwnerForUser(context.Context, uuid.UUID, models.CRMProvider, uuid.UUID) (string, error) {
	return "", errors.New("owner lookup failed")
}

func TestExecutePushDealUpdatesLinkedOpportunity(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	dealID := uuid.New()
	stageID := uuid.New()
	extDealID := uuid.New()

	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
		linksByLocal: map[uuid.UUID]*models.CRMExternalLink{
			dealID:  {OrganizationID: orgID, Provider: provider, ObjectType: models.CRMObjectDeal, LocalID: dealID, ExternalID: extDealID.String()},
			stageID: {OrganizationID: orgID, Provider: provider, ObjectType: models.CRMObjectStage, LocalID: stageID, ExternalID: "PROPOSAL"},
		},
	}
	var patchedStage string
	var patchedCloseDate string
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodPatch && strings.HasSuffix(r.URL.Path, "/rest/opportunities/"+extDealID.String()) {
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			patchedStage, _ = body["stage"].(string)
			patchedCloseDate, _ = body["closeDate"].(string)
			_, _ = io.WriteString(w, `{"data":{"updateOpportunity":{"id":"`+extDealID.String()+`","name":"Deal","stage":"PROPOSAL"}}}`)
			return
		}
		t.Fatalf("unexpected request %s %s", r.Method, r.URL.Path)
	})
	closeAt := time.Date(2026, 6, 15, 0, 0, 0, 0, time.UTC)
	crmStub := &stubCRMRead{deal: &models.Deal{ID: dealID, OrganizationID: orgID, Name: "Deal", StageID: stageID, Currency: "USD", ExpectedCloseDate: &closeAt}}
	svc := New(Deps{Repo: repo, CRM: crmStub, Connections: &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}}})
	svc.testClient = client

	err := svc.execute(context.Background(), &models.CRMSyncJob{
		OrganizationID: orgID,
		Kind:           models.CRMJobPushDeal,
		Payload:        map[string]any{"local_id": dealID.String()},
	}, repo.target)
	if err != nil {
		t.Fatalf("execute CRMJobPushDeal failed: %v", err)
	}
	if patchedStage != "PROPOSAL" {
		t.Fatalf("expected PATCH stage PROPOSAL, got %q", patchedStage)
	}
	if patchedCloseDate != "2026-06-15T00:00:00Z" {
		t.Fatalf("expected RFC3339 closeDate, got %q", patchedCloseDate)
	}
}

type stubCRMRead struct {
	repository.CRMRepository
	deal *models.Deal
}

func (s *stubCRMRead) GetDeal(context.Context, uuid.UUID, uuid.UUID) (*models.Deal, error) {
	return s.deal, nil
}

func TestMetadataPaginatesObjects(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	wsID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, WorkspaceID: wsID.String(), State: models.TwentyTargetActive, Generation: 1},
	}
	calls := 0
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		calls++
		if calls == 1 {
			_, _ = io.WriteString(w, `{"data":[{"id":"`+uuid.NewString()+`","workspaceId":"`+wsID.String()+`","nameSingular":"company","namePlural":"companies","labelSingular":"Company","labelPlural":"Companies","isActive":true}],"pageInfo":{"hasNextPage":true,"endCursor":"c2"},"errors":[]}`)
			return
		}
		objID := uuid.NewString()
		_, _ = io.WriteString(w, `{"data":[{"id":"`+objID+`","workspaceId":"`+wsID.String()+`","nameSingular":"person","namePlural":"people","labelSingular":"Person","labelPlural":"People","isActive":true,"fields":[{"id":"`+uuid.NewString()+`","objectMetadataId":"`+objID+`","workspaceId":"`+wsID.String()+`","name":"jobTitle","label":"Job Title","type":"TEXT","isActive":true,"isSystem":false}]}],"pageInfo":{"hasNextPage":false},"errors":[]}`)
	})
	svc := New(Deps{Repo: repo, Connections: &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}}})
	svc.testClient = client

	meta, xerr := svc.Metadata(context.Background(), orgID)
	if xerr != nil {
		t.Fatalf("Metadata failed: %v", xerr)
	}
	if calls != 2 || len(meta.Properties) != 1 || meta.Properties[0].Name != "jobTitle" {
		t.Fatalf("expected paginated Metadata to find jobTitle on page 2, calls=%d props=%+v", calls, meta.Properties)
	}
}

func TestUpdateSettingsReadinessProbeRejectsUnauthorizedTarget(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	wsID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: models.CRMProviderNative},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, WorkspaceID: wsID.String(), Origin: "https://acme.twenty.com", State: models.TwentyTargetPending, Generation: 1},
	}
	conns := &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty, Status: models.IntegrationStatusConnected}}
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = io.WriteString(w, `{"error":"unauthorized"}`)
	})
	svc := New(Deps{Repo: repo, Connections: conns})
	svc.testClient = client

	p := provider
	_, xerr := svc.UpdateSettings(context.Background(), orgID, &models.UpdateCRMSettings{Provider: &p, ConnectionID: &connID})
	if xerr == nil || xerr.Identifier != "crm_reauth_required" {
		t.Fatalf("expected crm_reauth_required when readiness probe returns 401, got %+v", xerr)
	}
}

func TestEnsureWebhooksRequiresRoles(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
	}
	conns := &auditHealthConn{
		config: map[string]any{"origin": "https://crm.example.test", "api_key": "k", "webhook_secret": "whsec_test_1234"},
		conn:   &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty},
	}
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodGet && strings.Contains(r.URL.Path, "webhooks") {
			_, _ = io.WriteString(w, `{"data":[]}`)
			return
		}
		if r.Method == http.MethodPost && r.URL.Path == "/metadata" {
			_, _ = io.WriteString(w, `{"data":{"getRoles":[]}}`)
			return
		}
		_, _ = io.WriteString(w, `{"data":[]}`)
	})
	svc := New(Deps{Repo: repo, Connections: conns, PublicURL: "https://app.example.test"})
	svc.testClient = client
	if err := svc.EnsureWebhooksForOrgSync(context.Background(), orgID, connID, true); err == nil {
		t.Fatal("expected error when Twenty returns no workspace roles")
	}
}

func TestSettingsPopulatesAccountFromTargetAndConnection(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	wsID := uuid.NewString()
	repo := &auditBatchRepo{
		settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
		target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, Origin: "https://twenty.aurumor.com/", WorkspaceID: wsID, State: models.TwentyTargetActive},
	}
	conns := &auditHealthConn{
		conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty, Label: "Twenty E2E", Status: models.IntegrationStatusConnected, Health: "healthy"},
	}
	svc := New(Deps{Repo: repo, Connections: conns})
	out, xerr := svc.Settings(context.Background(), orgID)
	if xerr != nil || out.Account == nil {
		t.Fatalf("Settings failed: %v %+v", xerr, out)
	}
	if out.Account.ExternalID != wsID || out.Account.Name != "Twenty E2E" || out.Account.AppURL != "https://twenty.aurumor.com" {
		t.Fatalf("unexpected Account hydration: %+v", out.Account)
	}
}

type stubSaveCheckpointRepo struct {
	*auditBatchRepo
}

func (r *stubSaveCheckpointRepo) SaveTwentyCheckpoint(context.Context, *models.TwentyPullCheckpoint, uuid.UUID) (bool, error) {
	return true, nil
}

func TestPullPrepareWindowBuffersClockSkewAndCapsCompletedThrough(t *testing.T) {
	orgID := uuid.New()
	prev := time.Now().UTC().Add(-2 * time.Minute)
	cp := &models.TwentyPullCheckpoint{
		OrganizationID:   orgID,
		Generation:       1,
		ObjectKind:       kindOpportunity,
		CompletedThrough: &prev,
	}
	p := &Puller{Deps: PullDeps{Checkpoints: &stubSaveCheckpointRepo{auditBatchRepo: &auditBatchRepo{}}}}
	before := time.Now().UTC()
	if err := p.prepareWindow(context.Background(), cp, uuid.New(), 1); err != nil {
		t.Fatalf("prepareWindow failed: %v", err)
	}
	if cp.WindowLower == nil || !cp.WindowLower.Equal(prev.Add(-time.Minute)) {
		t.Fatalf("expected WindowLower = prev - 1m, got %v", cp.WindowLower)
	}
	if cp.WindowUpper == nil || !cp.WindowUpper.After(before.Add(4*time.Second)) {
		t.Fatalf("expected WindowUpper buffered ahead of now, got %v", cp.WindowUpper)
	}
	advanceCheckpointWindow(cp, PageInfo{HasNextPage: false})
	if cp.CompletedThrough == nil || cp.CompletedThrough.After(time.Now().UTC().Add(time.Second)) {
		t.Fatalf("expected CompletedThrough capped to current time, got %v", cp.CompletedThrough)
	}
}

type recoveredOpRepo struct {
	*taskAndDeleteRepo
	op         *models.TwentyOperation
	upsertLink int
}

func (r *recoveredOpRepo) PrepareTwentyOperation(context.Context, uuid.UUID, int64, int64, string, uuid.UUID) (*models.TwentyOperation, error) {
	return r.op, nil
}

func (r *recoveredOpRepo) UpsertLink(_ context.Context, l *models.CRMExternalLink) error {
	r.upsertLink++
	if r.linksByLocal == nil {
		r.linksByLocal = map[uuid.UUID]*models.CRMExternalLink{}
	}
	r.linksByLocal[l.LocalID] = l
	return nil
}

func TestPushDealUpdateAppliesPatchWhenUnlinkedCreateRecoversCompletedOp(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	dealID := uuid.New()
	stageID := uuid.New()
	extDealID := uuid.New()

	var patchBody map[string]any
	patchCalls := 0
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodPatch && strings.HasSuffix(r.URL.Path, "/rest/opportunities/"+extDealID.String()) {
			patchCalls++
			raw, _ := io.ReadAll(r.Body)
			_ = json.Unmarshal(raw, &patchBody)
			_, _ = io.WriteString(w, `{"data":{"updateOpportunity":{"id":"`+extDealID.String()+`","name":"Updated Name","stage":"MEETING"}},"errors":[]}`)
			return
		}
		t.Errorf("unexpected Twenty request %s %s", r.Method, r.URL.Path)
		http.Error(w, "unexpected request", http.StatusInternalServerError)
	})
	repo := &recoveredOpRepo{
		taskAndDeleteRepo: &taskAndDeleteRepo{
			auditBatchRepo: &auditBatchRepo{
				settings: &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
				target:   &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
				linksByLocal: map[uuid.UUID]*models.CRMExternalLink{
					stageID: {OrganizationID: orgID, Provider: provider, ObjectType: models.CRMObjectStage, LocalID: stageID, ExternalID: "MEETING"},
				},
			},
		},
		op: &models.TwentyOperation{
			ID:               uuid.New(),
			OrganizationID:   orgID,
			Generation:       1,
			ConfigurationRev: 1,
			ObjectKind:       kindOpportunity,
			LocalOperationID: dealID,
			State:            models.TwentyOperationCompleted,
			ExternalID:       &extDealID,
		},
	}
	svc := New(Deps{
		Repo:        repo,
		Connections: &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
	})
	svc.testClient = client

	newName := "Updated Name"
	_, xerr := svc.PushDealUpdate(context.Background(), orgID, &models.Deal{ID: dealID, StageID: stageID, Name: "Old Name"}, &models.UpdateDeal{Name: &newName})
	if xerr != nil {
		t.Fatalf("PushDealUpdate failed: %v", xerr)
	}
	if repo.upsertLink == 0 {
		t.Fatal("expected PushDealUpdate to persist recovered link")
	}
	if patchCalls != 1 || patchBody["name"] != "Updated Name" {
		t.Fatalf("expected UpdateOpportunity PATCH with updated name after recovering completed op, calls=%d body=%#v", patchCalls, patchBody)
	}
}

func TestPushTaskUpdateAppliesPatchWhenUnlinkedCreateRecoversCompletedOp(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	taskID := uuid.New()
	extTaskID := uuid.New()

	var patchBody map[string]any
	patchCalls := 0
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodPatch && strings.HasSuffix(r.URL.Path, "/rest/tasks/"+extTaskID.String()) {
			patchCalls++
			raw, _ := io.ReadAll(r.Body)
			_ = json.Unmarshal(raw, &patchBody)
			_, _ = io.WriteString(w, `{"data":{"updateTask":{"id":"`+extTaskID.String()+`","title":"Updated Task","status":"DONE"}},"errors":[]}`)
			return
		}
		t.Errorf("unexpected Twenty request %s %s", r.Method, r.URL.Path)
		http.Error(w, "unexpected request", http.StatusInternalServerError)
	})
	repo := &recoveredOpRepo{
		taskAndDeleteRepo: &taskAndDeleteRepo{
			auditBatchRepo: &auditBatchRepo{
				settings:     &repository.CRMSettingsRow{OrganizationID: orgID, Provider: provider, ConnectionID: &connID},
				target:       &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
				linksByLocal: map[uuid.UUID]*models.CRMExternalLink{},
			},
		},
		op: &models.TwentyOperation{
			ID:               uuid.New(),
			OrganizationID:   orgID,
			Generation:       1,
			ConfigurationRev: 1,
			ObjectKind:       kindTask,
			LocalOperationID: taskID,
			State:            models.TwentyOperationCompleted,
			ExternalID:       &extTaskID,
		},
	}
	svc := New(Deps{
		Repo:        repo,
		Connections: &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
	})
	svc.testClient = client

	newTitle := "Updated Task"
	if xerr := svc.PushTaskUpdate(context.Background(), orgID, &models.CRMTask{ID: taskID, Title: "Old Task", Status: models.CRMTaskStatusPending}, &models.UpdateCRMTask{Title: &newTitle}); xerr != nil {
		t.Fatalf("PushTaskUpdate failed: %v", xerr)
	}
	if repo.upsertLink == 0 {
		t.Fatal("expected PushTaskUpdate to persist recovered link")
	}
	if patchCalls != 1 || patchBody["title"] != "Updated Task" {
		t.Fatalf("expected UpdateTask PATCH with updated title after recovering completed op, calls=%d body=%#v", patchCalls, patchBody)
	}
}

func TestPeoplePusherSkipsPullOnlyJobTitle(t *testing.T) {
	orgID := uuid.New()
	connID := uuid.New()
	contactID := uuid.New()
	extPersonID := uuid.New()

	var patchBody map[string]any
	client := newTestTwentyClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/rest/people/"+extPersonID.String()):
			_, _ = io.WriteString(w, `{"data":{"person":{"id":"`+extPersonID.String()+`","name":{"firstName":"Ada","lastName":"Lovelace"},"emails":{"primaryEmail":"ada@example.test"},"jobTitle":"Remote CTO"}},"errors":[]}`)
		case r.Method == http.MethodPatch && strings.HasSuffix(r.URL.Path, "/rest/people/"+extPersonID.String()):
			raw, _ := io.ReadAll(r.Body)
			_ = json.Unmarshal(raw, &patchBody)
			_, _ = io.WriteString(w, `{"data":{"updatePerson":{"id":"`+extPersonID.String()+`","name":{"firstName":"Ada","lastName":"Updated"},"emails":{"primaryEmail":"ada@example.test"},"jobTitle":"Remote CTO"}},"errors":[]}`)
		default:
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
			http.Error(w, "unexpected request", http.StatusInternalServerError)
		}
	})

	repo := &recoveredOpRepo{
		taskAndDeleteRepo: &taskAndDeleteRepo{
			auditBatchRepo: &auditBatchRepo{
				settings: &repository.CRMSettingsRow{
					OrganizationID: orgID,
					Provider:       provider,
					ConnectionID:   &connID,
					Config: models.CRMProviderConfig{
						FieldDirection: map[string]string{
							"job_title": models.CRMFieldPull,
						},
					},
				},
				target: &models.TwentyTargetBinding{OrganizationID: orgID, ConnectionID: &connID, State: models.TwentyTargetActive, Generation: 1},
				linksByLocal: map[uuid.UUID]*models.CRMExternalLink{
					contactID: {OrganizationID: orgID, Provider: provider, ObjectType: kindContact, LocalID: contactID, ExternalID: extPersonID.String()},
				},
			},
		},
	}
	pusher := PeoplePusher{
		Repo:        repo,
		Connections: &auditHealthConn{conn: &models.IntegrationConnection{ID: connID, OrganizationID: orgID, Provider: models.IntegrationTwenty}},
		ClientFactoryTarget: func(context.Context, uuid.UUID, uuid.UUID, *models.TwentyTargetBinding) (*Client, error) {
			return client, nil
		},
	}
	lastName := "Updated"
	jobTitle := "Local Intern"
	res, err := pusher.PushContact(context.Background(), orgID, connID, ContactProjection{
		LocalID:      contactID,
		PrimaryEmail: "ada@example.test",
		LastName:     &lastName,
		JobTitle:     &jobTitle,
	})
	if err != nil {
		t.Fatalf("PushContact failed: %v", err)
	}
	if !res.Changed {
		t.Fatal("expected LastName update to run")
	}
	if _, hasJobTitle := patchBody["jobTitle"]; hasJobTitle {
		t.Fatalf("expected pull-only job_title to be omitted from PATCH body, got %#v", patchBody)
	}
}

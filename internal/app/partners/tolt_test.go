package partners

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/warmbly/warmbly/internal/models"
)

type memStore struct {
	Store
	mu        sync.Mutex
	refs      map[uuid.UUID]*models.PartnerReferral
	attempted map[uuid.UUID]time.Time
}

func (m *memStore) RecordPartnerReferral(_ context.Context, orgID uuid.UUID, clickID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if _, ok := m.refs[orgID]; !ok {
		m.refs[orgID] = &models.PartnerReferral{OrganizationID: orgID, ClickID: clickID, CreatedAt: time.Now()}
	}
	return nil
}

func (m *memStore) GetPartnerReferral(_ context.Context, orgID uuid.UUID) (*models.PartnerReferral, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	ref, ok := m.refs[orgID]
	if !ok {
		return nil, nil
	}
	cp := *ref
	return &cp, nil
}

func (m *memStore) MarkPartnerLeadReported(_ context.Context, orgID uuid.UUID, customerID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.refs[orgID].CustomerID = customerID
	return nil
}

func (m *memStore) ClaimPartnerLead(_ context.Context, orgID uuid.UUID, clickID string) (bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.attempted[orgID] = time.Now()
	return m.refs[orgID].ClickID == clickID, nil
}

// ListUnreportedPartnerReferrals mirrors the SQL: never-tried first, then least recently tried, then oldest.
func (m *memStore) ListUnreportedPartnerReferrals(_ context.Context, after, before time.Time, limit int) ([]models.PartnerReferral, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []models.PartnerReferral
	for _, ref := range m.refs {
		if ref.CustomerID == "" && !ref.CreatedAt.Before(after) && ref.CreatedAt.Before(before) {
			out = append(out, *ref)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		ai, aok := m.attempted[out[i].OrganizationID]
		aj, bok := m.attempted[out[j].OrganizationID]
		if aok != bok {
			return !aok
		}
		if aok && !ai.Equal(aj) {
			return ai.Before(aj)
		}
		return out[i].CreatedAt.Before(out[j].CreatedAt)
	})
	if len(out) > limit {
		out = out[:limit]
	}
	return out, nil
}

type fakeTolt struct {
	mu     sync.Mutex
	status int
	// failClicks answers 404 for these click ids whatever status says.
	failClicks map[string]bool
	leads      []map[string]any
	auth       []string
	got        chan struct{}
}

func newFakeTolt(t *testing.T, status int) (*fakeTolt, *httptest.Server) {
	f := &fakeTolt{status: status, got: make(chan struct{}, 8)}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/clicks/") {
			_ = json.NewEncoder(w).Encode(map[string]any{"success": true, "data": click{ID: strings.TrimPrefix(r.URL.Path, "/clicks/"), PartnerID: "part_1"}})
			return
		}
		if r.Method != http.MethodPost || r.URL.Path != "/customers" {
			t.Errorf("unexpected %s %s", r.Method, r.URL.Path)
		}
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		f.mu.Lock()
		f.leads = append(f.leads, body)
		f.auth = append(f.auth, r.Header.Get("Authorization"))
		status := f.status
		if click, _ := body["click_id"].(string); f.failClicks[click] {
			status = http.StatusNotFound
		}
		f.mu.Unlock()
		w.WriteHeader(status)
		if status >= 400 {
			_, _ = w.Write([]byte(`{"code":"not_found","message":"Click not found: sk_secret_echo"}`))
		} else {
			body["id"] = "cus_1"
			_ = json.NewEncoder(w).Encode(map[string]any{"success": true, "data": body})
		}
		f.got <- struct{}{}
	}))
	t.Cleanup(srv.Close)
	return f, srv
}

func newService(t *testing.T, srv *httptest.Server) (*Service, *memStore) {
	store := &memStore{refs: map[uuid.UUID]*models.PartnerReferral{}, attempted: map[uuid.UUID]time.Time{}}
	s := New("tolt_test_key", store)
	s.baseURL = srv.URL
	return s, store
}

func waitFor(t *testing.T, ch chan struct{}) {
	t.Helper()
	select {
	case <-ch:
	case <-time.After(3 * time.Second):
		t.Fatal("Tolt was never called")
	}
}

func TestNewIsOffWithoutAKey(t *testing.T) {
	if New("  ", &memStore{}) != nil {
		t.Fatal("an empty TOLT_API_KEY must leave the program off")
	}
}

func TestSignupReportsTheLead(t *testing.T) {
	f, srv := newFakeTolt(t, http.StatusOK)
	s, store := newService(t, srv)
	org := uuid.New()

	_ = store.RecordPartnerReferral(context.Background(), org, "clk_cl1ck_ID-9")
	s.RecordSignup(context.Background(), org, "clk_cl1ck_ID-9", Customer{Email: "owner@example.com", Name: "Ada Lovelace"})
	waitFor(t, f.got)
	// The background report stamps the row after Tolt answers.
	deadline := time.Now().Add(2 * time.Second)
	for {
		ref, _ := store.GetPartnerReferral(context.Background(), org)
		if ref.CustomerID != "" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("lead was never marked reported")
		}
		time.Sleep(10 * time.Millisecond)
	}

	f.mu.Lock()
	lead, auth := f.leads[0], f.auth[0]
	f.mu.Unlock()
	if auth != "Bearer tolt_test_key" {
		t.Fatalf("authorization = %q", auth)
	}
	want := map[string]any{
		"click_id": "clk_cl1ck_ID-9", "partner_id": "part_1", "customer_id": org.String(),
		"email": "owner@example.com", "name": "Ada Lovelace",
	}
	for k, v := range want {
		if lead[k] != v {
			t.Errorf("%s = %v, want %v", k, lead[k], v)
		}
	}
}

func TestForgedClickIDIsNeitherStoredNorSent(t *testing.T) {
	f, srv := newFakeTolt(t, http.StatusOK)
	s, store := newService(t, srv)
	org := uuid.New()
	s.RecordSignup(context.Background(), org, `x"><script>`, Customer{})
	if ref, _ := store.GetPartnerReferral(context.Background(), org); ref != nil {
		t.Fatal("a click id Tolt could not have issued must not be stored")
	}
	select {
	case <-f.got:
		t.Fatal("Tolt must not be called for a refused click id")
	case <-time.After(100 * time.Millisecond):
	}
}

func TestReportErrorNamesTheCodeButNotTheKeyOrMessage(t *testing.T) {
	_, srv := newFakeTolt(t, http.StatusNotFound)
	s, store := newService(t, srv)
	org := uuid.New()
	_ = store.RecordPartnerReferral(context.Background(), org, "abc")
	err := s.reportLead(context.Background(), org, "abc", Customer{})
	if err == nil {
		t.Fatal("want an error for a 404")
	}
	msg := err.Error()
	if !strings.Contains(msg, "404") || !strings.Contains(msg, "not_found") {
		t.Fatalf("error should name status and code: %q", msg)
	}
	if strings.Contains(msg, "tolt_test_key") || strings.Contains(msg, "sk_secret_echo") {
		t.Fatalf("error leaks a secret or Tolt's message: %q", msg)
	}
}

func TestSweepReportsOnlySettledRecentUnreportedSignups(t *testing.T) {
	f, srv := newFakeTolt(t, http.StatusOK)
	s, store := newService(t, srv)
	now := time.Now()
	stuck, fresh, stale := uuid.New(), uuid.New(), uuid.New()
	store.refs[stuck] = &models.PartnerReferral{OrganizationID: stuck, ClickID: "stuck", CreatedAt: now.Add(-time.Hour)}
	store.refs[fresh] = &models.PartnerReferral{OrganizationID: fresh, ClickID: "fresh", CreatedAt: now.Add(-time.Minute)}
	store.refs[stale] = &models.PartnerReferral{OrganizationID: stale, ClickID: "stale", CreatedAt: now.Add(-8 * 24 * time.Hour)}

	s.retryUnreported(context.Background(), now)

	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.leads) != 1 || f.leads[0]["click_id"] != "stuck" || f.leads[0]["customer_id"] != stuck.String() {
		t.Fatalf("sweep sent %v, want only the settled unreported signup", f.leads)
	}
	if ref, _ := store.GetPartnerReferral(context.Background(), stuck); ref.CustomerID == "" {
		t.Fatal("a swept lead Tolt accepted must be marked reported")
	}
}

// A full batch of clicks Tolt keeps refusing must not starve a later signup.
func TestSweepRotatesPastReferralsThatKeepFailing(t *testing.T) {
	f, srv := newFakeTolt(t, http.StatusOK)
	f.got = make(chan struct{}, 512)
	f.failClicks = map[string]bool{}
	s, store := newService(t, srv)
	now := time.Now()
	for i := 0; i < retryBatch; i++ {
		org := uuid.New()
		click := fmt.Sprintf("bad%d", i)
		f.failClicks[click] = true
		store.refs[org] = &models.PartnerReferral{OrganizationID: org, ClickID: click, CreatedAt: now.Add(-2 * time.Hour)}
	}
	good := uuid.New()
	store.refs[good] = &models.PartnerReferral{OrganizationID: good, ClickID: "good", CreatedAt: now.Add(-time.Hour)}

	s.retryUnreported(context.Background(), now)
	s.retryUnreported(context.Background(), now)

	if ref, _ := store.GetPartnerReferral(context.Background(), good); ref.CustomerID == "" {
		t.Fatal("the valid referral was starved by a batch of failing ones")
	}
}

package store

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/repository"
)

type memAttempt struct {
	a    repository.StoreConnectAttempt
	used bool
}

func (m *memConnections) PutConnectAttempt(_ context.Context, a repository.StoreConnectAttempt) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.attempts == nil {
		m.attempts = map[string]*memAttempt{}
	}
	m.attempts[a.SessionID] = &memAttempt{a: a}
	return nil
}

func (m *memConnections) ClaimConnectAttempt(_ context.Context, id string) (*repository.StoreConnectAttempt, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	at := m.attempts[id]
	if at == nil || at.used || !time.Now().Before(at.a.ExpiresAt) {
		return nil, nil
	}
	at.used = true
	a := at.a
	return &a, nil
}

func (m *memConnections) ReleaseConnectAttempt(_ context.Context, id string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if at := m.attempts[id]; at != nil {
		at.used = false
	}
	return nil
}

// connectStub is GraphKit's connect flow, partner balance, price list and webhook endpoint.
type connectStub struct {
	srv         *httptest.Server
	mu          sync.Mutex
	key         string
	challenge   string
	code        string
	hookURL     string
	puts        []map[string]any
	hookCalls   int
	connectAuth []string
}

func newConnectStub(t *testing.T, key string) *connectStub {
	t.Helper()
	st := &connectStub{key: key, code: "code_123"}
	st.srv = httptest.NewServer(http.HandlerFunc(st.serve))
	t.Cleanup(st.srv.Close)
	return st
}

func (st *connectStub) serve(w http.ResponseWriter, r *http.Request) {
	st.mu.Lock()
	defer st.mu.Unlock()
	if strings.HasPrefix(r.URL.Path, "/connect/") {
		st.connectAuth = append(st.connectAuth, r.Header.Get("Authorization")+r.Header.Get("Idempotency-Key"))
	}
	switch {
	case r.Method == http.MethodPost && r.URL.Path == "/connect/sessions":
		var in graphkit.PartnerConnectInput
		_ = json.NewDecoder(r.Body).Decode(&in)
		st.challenge = in.CodeChallenge
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(map[string]any{"object": "connect_session", "id": "pcs_1", "url": "https://app.graphkit.example/connect/tok",
			"status": "pending", "mode": in.Mode, "expires_at": time.Now().Add(time.Hour)})
		return
	case r.Method == http.MethodPost && r.URL.Path == "/connect/sessions/pcs_1/token":
		var in map[string]string
		_ = json.NewDecoder(r.Body).Decode(&in)
		if in["code"] != st.code || graphkit.CodeChallenge(in["code_verifier"]) != st.challenge {
			w.WriteHeader(http.StatusBadRequest)
			_, _ = w.Write([]byte(`{"error":{"code":"invalid_grant","message":"wrong code"}}`))
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"object": "connect_token", "api_key": st.key, "livemode": strings.HasPrefix(st.key, "gk_live_"),
			"key": map[string]string{"id": "key_1", "name": "Warmbly"}, "organization": map[string]string{"name": "Acme"}})
		return
	}
	if r.Header.Get("Authorization") != "Bearer "+st.key {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":{"code":"unauthorized","message":"bad key"}}`))
		return
	}
	switch r.URL.Path {
	case "/partner/balance":
		_, _ = w.Write([]byte(`{"balance_micros":5000000,"currency":"USD","livemode":true}`))
	case "/pricing":
		_, _ = w.Write([]byte(`{"currency":"USD","domains":[],"mailboxes":[],"limits":{}}`))
	case "/partner/webhook":
		st.hookCalls++
		if r.Method == http.MethodPut {
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			body["idempotency_key"] = r.Header.Get("Idempotency-Key")
			st.puts = append(st.puts, body)
			st.hookURL, _ = body["url"].(string)
			_, _ = w.Write([]byte(`{"url":"` + st.hookURL + `","events":["*"],"secret":"whsec_from_graphkit"}`))
			return
		}
		if st.hookURL == "" {
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"error":{"code":"not_found","message":"none"}}`))
			return
		}
		_, _ = w.Write([]byte(`{"url":"` + st.hookURL + `","events":["*"]}`))
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

func connectEnv(t *testing.T, public string) {
	t.Helper()
	t.Setenv("APP_ENV", "development")
	t.Setenv("API_PUBLIC_URL", "")
	t.Setenv("BACKEND_PUBLIC_URL", public)
}

// approve runs start and pulls the approval GraphKit would put on the return address.
func approve(t *testing.T, s *Service, st *connectStub, by uuid.UUID) *ConnectStart {
	t.Helper()
	out, err := s.StartConnect(context.Background(), ConnectStartInput{APIURL: st.srv.URL,
		ReturnURL: "https://admin.example.com/health?tab=integrations", Mode: "live"}, "https://admin.example.com", by)
	if err != nil {
		t.Fatal(err)
	}
	if out.ConnectSession != "pcs_1" || out.URL != "https://app.graphkit.example/connect/tok" || out.Mode != "live" {
		t.Fatalf("start: %+v", out)
	}
	return out
}

func TestConnectingGraphKitSavesTheKeyAndRegistersTheWebhook(t *testing.T) {
	connectEnv(t, "https://warmbly.example.com")
	ctx := context.Background()
	conns := &memConnections{}
	s := offStore(t, conns, config.GraphKit{})
	st := newConnectStub(t, "gk_live_issued")
	admin := uuid.New()
	approve(t, s, st, admin)

	if _, err := s.CompleteConnect(ctx, ConnectCompleteInput{ConnectSession: "pcs_1", Code: st.code}, uuid.New()); code(err) != CodeConnectNotFound {
		t.Fatalf("another admin finishing: %v", err)
	}
	if _, err := s.CompleteConnect(ctx, ConnectCompleteInput{ConnectSession: "pcs_1", Code: "wrong"}, admin); code(err) != CodeConnectRejected {
		t.Fatalf("wrong code: %v", err)
	}
	// A refused code spends the attempt, as GraphKit spends the session.
	if _, err := s.CompleteConnect(ctx, ConnectCompleteInput{ConnectSession: "pcs_1", Code: st.code}, admin); code(err) != CodeConnectClosed {
		t.Fatalf("after a refused code: %v", err)
	}

	approve(t, s, st, admin)
	view, err := s.CompleteConnect(ctx, ConnectCompleteInput{ConnectSession: "pcs_1", Code: st.code}, admin)
	if err != nil {
		t.Fatal(err)
	}
	if !s.Enabled() || view.Source != SourceSettings || view.Organization != "Acme" || !view.APIKeySet || !view.WebhookSecretSet {
		t.Fatalf("view: %+v", view)
	}
	if view.Webhook == nil || view.Webhook.Status != WebhookRegistered || view.Webhook.URL != "https://warmbly.example.com/v1/webhooks/graphkit" {
		t.Fatalf("webhook: %+v", view.Webhook)
	}
	if conns.row.APIKey != "gk_live_issued" || conns.row.WebhookSecret != "whsec_from_graphkit" || conns.row.APIURL != st.srv.URL {
		t.Fatalf("stored: %+v", conns.row)
	}
	if len(st.puts) != 1 || st.puts[0]["url"] != "https://warmbly.example.com/v1/webhooks/graphkit" || st.puts[0]["idempotency_key"] == "" {
		t.Fatalf("puts: %+v", st.puts)
	}
	if events, _ := st.puts[0]["events"].([]any); len(events) != 1 || events[0] != "*" {
		t.Fatalf("events: %+v", st.puts[0]["events"])
	}
	for _, a := range st.connectAuth {
		if a != "" {
			t.Fatalf("a connect call carried Authorization or an Idempotency-Key: %q", a)
		}
	}
	if _, err := s.CompleteConnect(ctx, ConnectCompleteInput{ConnectSession: "pcs_1", Code: st.code}, admin); code(err) != CodeConnectClosed {
		t.Fatalf("second use: %v", err)
	}
}

func TestAWebhookPointingElsewhereIsLeftAlone(t *testing.T) {
	connectEnv(t, "https://warmbly.example.com")
	conns := &memConnections{}
	s := offStore(t, conns, config.GraphKit{})
	st := newConnectStub(t, "gk_live_issued")
	st.hookURL = "https://other.example.com/hooks/graphkit"
	admin := uuid.New()
	approve(t, s, st, admin)
	view, err := s.CompleteConnect(context.Background(), ConnectCompleteInput{ConnectSession: "pcs_1", Code: st.code}, admin)
	if err != nil {
		t.Fatal(err)
	}
	if view.Webhook.Status != WebhookElsewhere || view.Webhook.ExistingURL != "https://other.example.com/hooks/graphkit" {
		t.Fatalf("webhook: %+v", view.Webhook)
	}
	if len(st.puts) != 0 || conns.row.WebhookSecret != "" || view.WebhookSecretSet || !s.Enabled() {
		t.Fatalf("overwrote it: puts %v, row %+v", st.puts, conns.row)
	}
}

func TestAManualSaveRegistersTheWebhookUnlessASecretWasTyped(t *testing.T) {
	ctx := context.Background()
	t.Run("no public address", func(t *testing.T) {
		connectEnv(t, "")
		conns := &memConnections{}
		s := offStore(t, conns, config.GraphKit{})
		st := newConnectStub(t, "gk_live_good")
		view, err := s.SaveConnection(ctx, ConnectionInput{APIURL: st.srv.URL, APIKey: "gk_live_good"}, uuid.New())
		if err != nil || view.Webhook.Status != WebhookNoPublicURL || st.hookCalls != 0 || !s.Enabled() {
			t.Fatalf("%+v, %v, %d calls", view, err, st.hookCalls)
		}
	})
	t.Run("live key and an http address", func(t *testing.T) {
		connectEnv(t, "http://localhost:8080")
		s := offStore(t, &memConnections{}, config.GraphKit{})
		st := newConnectStub(t, "gk_live_good")
		view, err := s.SaveConnection(ctx, ConnectionInput{APIURL: st.srv.URL, APIKey: "gk_live_good"}, uuid.New())
		if err != nil || view.Webhook.Status != WebhookNoPublicURL || st.hookCalls != 0 {
			t.Fatalf("%+v, %v", view, err)
		}
	})
	t.Run("test key and a local address", func(t *testing.T) {
		connectEnv(t, "http://localhost:8080")
		conns := &memConnections{}
		s := offStore(t, conns, config.GraphKit{})
		st := newConnectStub(t, "gk_test_good")
		view, err := s.SaveConnection(ctx, ConnectionInput{APIURL: st.srv.URL, APIKey: "gk_test_good"}, uuid.New())
		if err != nil || view.Webhook.Status != WebhookRegistered || conns.row.WebhookSecret != "whsec_from_graphkit" {
			t.Fatalf("%+v, %v", view, err)
		}
	})
	t.Run("already this instance", func(t *testing.T) {
		connectEnv(t, "https://warmbly.example.com/")
		conns := &memConnections{}
		s := offStore(t, conns, config.GraphKit{})
		st := newConnectStub(t, "gk_live_good")
		st.hookURL = "https://warmbly.example.com/v1/webhooks/graphkit"
		view, err := s.SaveConnection(ctx, ConnectionInput{APIURL: st.srv.URL, APIKey: "gk_live_good"}, uuid.New())
		if err != nil || view.Webhook.Status != WebhookRegistered || len(st.puts) != 1 || conns.row.WebhookSecret != "whsec_from_graphkit" {
			t.Fatalf("%+v, %v", view, err)
		}
	})
	t.Run("typed secret wins", func(t *testing.T) {
		connectEnv(t, "https://warmbly.example.com")
		conns := &memConnections{}
		s := offStore(t, conns, config.GraphKit{})
		st := newConnectStub(t, "gk_live_good")
		view, err := s.SaveConnection(ctx, ConnectionInput{APIURL: st.srv.URL, APIKey: "gk_live_good", WebhookSecret: "whsec_typed"}, uuid.New())
		if err != nil || view.Webhook.Status != WebhookManual || st.hookCalls != 0 || conns.row.WebhookSecret != "whsec_typed" {
			t.Fatalf("%+v, %v", view, err)
		}
	})
}

func TestStartingAConnectIsRefusedWhereItCannotFinish(t *testing.T) {
	connectEnv(t, "")
	ctx := context.Background()
	st := newConnectStub(t, "gk_live_x")
	in := ConnectStartInput{APIURL: st.srv.URL, ReturnURL: "https://admin.example.com/health"}

	env := offStore(t, &memConnections{}, config.GraphKit{APIKey: "gk_live_env"})
	if _, err := env.StartConnect(ctx, in, "", uuid.New()); code(err) != CodeConfiguredByEnv {
		t.Fatalf("env: %v", err)
	}
	if _, err := env.CompleteConnect(ctx, ConnectCompleteInput{ConnectSession: "pcs_1", Code: "c"}, uuid.New()); code(err) != CodeConfiguredByEnv {
		t.Fatalf("env complete: %v", err)
	}
	unsealed := offStore(t, &memConnections{unsealed: true}, config.GraphKit{})
	if _, err := unsealed.StartConnect(ctx, in, "", uuid.New()); code(err) != CodeSealingMissing {
		t.Fatalf("unsealed: %v", err)
	}
	s := offStore(t, &memConnections{}, config.GraphKit{})
	if _, err := s.StartConnect(ctx, in, "https://evil.example.com", uuid.New()); code(err) != CodeConnectReturnURL {
		t.Fatalf("another origin: %v", err)
	}
	bad := in
	bad.ReturnURL = "javascript:alert(1)"
	if _, err := s.StartConnect(ctx, bad, "", uuid.New()); code(err) != CodeConnectReturnURL {
		t.Fatalf("scheme: %v", err)
	}
	bad = in
	bad.Mode = "sandbox"
	if _, err := s.StartConnect(ctx, bad, "", uuid.New()); err == nil {
		t.Fatal("unknown mode accepted")
	}
	if _, err := s.CompleteConnect(ctx, ConnectCompleteInput{ConnectSession: "pcs_never", Code: "c"}, uuid.New()); code(err) != CodeConnectClosed {
		t.Fatalf("never started: %v", err)
	}
}

func TestTheSimulatorApprovesAtOnce(t *testing.T) {
	connectEnv(t, "")
	ctx := context.Background()
	conns := &memConnections{}
	s := offStore(t, conns, config.GraphKit{})
	admin := uuid.New()
	out, err := s.StartConnect(ctx, ConnectStartInput{APIURL: "fake", ReturnURL: "http://localhost:5174/health?tab=integrations", Mode: "test"}, "", admin)
	if err != nil {
		t.Fatal(err)
	}
	back, err := url.Parse(out.URL)
	if err != nil || back.Host != "localhost:5174" || back.Query().Get("status") != "approved" || back.Query().Get("graphkit_connect") != out.ConnectSession {
		t.Fatalf("return: %s, %v", out.URL, err)
	}
	view, err := s.CompleteConnect(ctx, ConnectCompleteInput{ConnectSession: out.ConnectSession, Code: back.Query().Get("code")}, admin)
	if err != nil {
		t.Fatal(err)
	}
	if view.Mode != ModeSimulator || !strings.HasPrefix(conns.row.APIKey, "gk_test_") || conns.row.APIURL != "fake" {
		t.Fatalf("view %+v, row %+v", view, conns.row)
	}
}

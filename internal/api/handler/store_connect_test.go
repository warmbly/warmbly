package handler

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/api/middleware"
	"github.com/warmbly/warmbly/internal/app/store"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/models"
)

// serveConnect sends one connect request as admin, behind the gates routes.go puts the routes behind.
func serveConnect(h *Handler, admin uuid.UUID, perms models.AdminPermission, fresh bool, path, body string) *httptest.ResponseRecorder {
	r := gin.New()
	r.Use(middleware.RequestIDMiddleware(), func(c *gin.Context) {
		session := &models.Session{UserID: admin}
		if fresh {
			now := time.Now()
			session.ReauthAt = &now
		}
		c.Set(middleware.SessionKey, session)
		c.Set(middleware.AdminPermissionsKey, perms)
		c.Set(middleware.AdminUserIDKey, admin)
		c.Next()
	})
	gate := middleware.RequireAdminPermission(models.AdminPermManageSettings)
	r.POST("/admin/store/connection/connect", gate, middleware.RequireFreshAuth(), h.AdminStartStoreConnect)
	r.POST("/admin/store/connection/connect/complete", gate, middleware.RequireFreshAuth(), h.AdminCompleteStoreConnect)
	w := httptest.NewRecorder()
	req := httptest.NewRequestWithContext(context.Background(), http.MethodPost, path, strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", "http://localhost:5174")
	r.ServeHTTP(w, req)
	return w
}

func TestConnectGraphKitIsGatedAndFinishesAgainstTheSimulator(t *testing.T) {
	t.Setenv("APP_ENV", "development")
	t.Setenv("BACKEND_PUBLIC_URL", "")
	t.Setenv("API_PUBLIC_URL", "")
	svc := store.New(store.Deps{Repo: nopStoreRepo{}})
	conns := &storeConns{}
	svc.WireConnectionSettings(conns, config.GraphKit{})
	h := &Handler{StoreService: svc}
	admin := uuid.New()
	const start, complete = "/admin/store/connection/connect", "/admin/store/connection/connect/complete"
	startBody := `{"api_url":"fake","mode":"test","return_url":"http://localhost:5174/health?tab=integrations"}`

	for _, path := range []string{start, complete} {
		if w := serveConnect(h, admin, models.AdminPermViewAnalytics, true, path, startBody); w.Code != http.StatusForbidden {
			t.Fatalf("%s without manage_settings: %d", path, w.Code)
		}
		if w := serveConnect(h, admin, models.AdminPermManageSettings, false, path, startBody); w.Code != http.StatusForbidden || responseCode(w) != "reauth_required" {
			t.Fatalf("%s without a fresh confirmation: %d %s", path, w.Code, w.Body.String())
		}
	}
	if w := serveConnect(h, admin, models.AdminPermManageSettings, true, start,
		`{"api_url":"fake","return_url":"https://elsewhere.example.com/x"}`); w.Code != http.StatusBadRequest || responseCode(w) != store.CodeConnectReturnURL {
		t.Fatalf("return to another origin: %d %s", w.Code, w.Body.String())
	}

	w := serveConnect(h, admin, models.AdminPermManageSettings, true, start, startBody)
	var started store.ConnectStart
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &started) != nil || started.Mode != "test" {
		t.Fatalf("start: %d %s", w.Code, w.Body.String())
	}
	back, err := url.Parse(started.URL)
	if err != nil || back.Query().Get("status") != "approved" {
		t.Fatalf("return: %s", started.URL)
	}
	if strings.Contains(w.Body.String(), "verifier") || svc.Enabled() {
		t.Fatalf("start leaked the verifier or connected early: %s", w.Body.String())
	}
	body, _ := json.Marshal(store.ConnectCompleteInput{ConnectSession: started.ConnectSession, Code: back.Query().Get("code")})
	w = serveConnect(h, admin, models.AdminPermManageSettings, true, complete, string(body))
	if w.Code != http.StatusOK || !svc.Enabled() || conns.row == nil || strings.Contains(w.Body.String(), conns.row.APIKey) {
		t.Fatalf("complete: %d %s", w.Code, w.Body.String())
	}
	var view store.ConnectionView
	if json.Unmarshal(w.Body.Bytes(), &view) != nil || view.Organization == "" || view.Webhook == nil || view.Webhook.Status != store.WebhookNoPublicURL {
		t.Fatalf("view: %s", w.Body.String())
	}
	if w := serveConnect(h, admin, models.AdminPermManageSettings, true, complete, string(body)); w.Code != http.StatusConflict ||
		responseCode(w) != store.CodeConnectClosed {
		t.Fatalf("replay: %d %s", w.Code, w.Body.String())
	}

	env := store.New(store.Deps{Repo: nopStoreRepo{}})
	env.WireConnectionSettings(&storeConns{}, config.GraphKit{APIURL: "fake"})
	if w := serveConnect(&Handler{StoreService: env}, admin, models.AdminPermManageSettings, true, start, startBody); w.Code != http.StatusConflict ||
		responseCode(w) != store.CodeConfiguredByEnv {
		t.Fatalf("configured by the environment: %d %s", w.Code, w.Body.String())
	}
}

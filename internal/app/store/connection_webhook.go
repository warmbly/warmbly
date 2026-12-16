package store

import (
	"context"
	"net"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/pkg/graphkit"
	"github.com/warmbly/warmbly/internal/pkg/safehttp"
	"github.com/warmbly/warmbly/internal/repository"
)

// What a save did about GraphKit's webhook. The store works without one: the reconcile loop polls GET /events every minute.
const (
	// WebhookRegistered: GraphKit now delivers to this instance and the secret it returned is stored.
	WebhookRegistered = "registered"
	// WebhookManual: the operator typed a webhook secret, so nothing was registered.
	WebhookManual = "manual"
	// WebhookElsewhere: the organization already delivers to another URL, which was left alone.
	WebhookElsewhere = "registered_elsewhere"
	// WebhookNoPublicURL: BACKEND_PUBLIC_URL and API_PUBLIC_URL name no address GraphKit can reach.
	WebhookNoPublicURL = "no_public_url"
	// WebhookFailed: GraphKit did not answer the registration.
	WebhookFailed = "failed"
)

const webhookRegisterTimeout = 15 * time.Second

// WebhookRegistration is what registering the webhook came to; it never fails a save.
type WebhookRegistration struct {
	Status string `json:"status"`
	// URL is this instance's webhook endpoint, or "" when it has no public address.
	URL string `json:"url"`
	// ExistingURL is where the organization already delivers, with WebhookElsewhere.
	ExistingURL string `json:"existing_url,omitempty"`
}

// publicWebhookURL is this instance's webhook endpoint when BACKEND_PUBLIC_URL (else API_PUBLIC_URL) names one GraphKit accepts:
// https on a public host, and for a test key also http or a private host.
func publicWebhookURL(sandbox bool) (string, bool) {
	var base string
	for _, key := range []string{"BACKEND_PUBLIC_URL", "API_PUBLIC_URL"} {
		if v := strings.TrimRight(strings.TrimSpace(os.Getenv(key)), "/"); v != "" {
			base = v
			break
		}
	}
	u, err := url.Parse(base)
	if base == "" || err != nil || u.Host == "" || u.User != nil {
		return "", false
	}
	private := privateHost(u.Hostname())
	switch {
	case u.Scheme == "https" && (!private || sandbox):
	case u.Scheme == "http" && private && sandbox:
	default:
		return "", false
	}
	return base + WebhookPath, true
}

func privateHost(host string) bool {
	host = strings.Trim(strings.ToLower(host), "[]")
	if host == "" || host == "localhost" || strings.HasSuffix(host, ".localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && safehttp.IsBlockedIP(ip)
}

func sameEndpoint(a, b string) bool {
	return strings.EqualFold(strings.TrimRight(strings.TrimSpace(a), "/"), strings.TrimRight(strings.TrimSpace(b), "/"))
}

// registerWebhook points the organization's webhook at this instance unless it already delivers elsewhere, and sets cfg's secret to the one GraphKit returns.
func (s *Service) registerWebhook(ctx context.Context, api graphkit.API, cfg *config.GraphKit, stored *repository.StoreConnection) *WebhookRegistration {
	endpoint, ok := publicWebhookURL(cfg.Sandbox() || cfg.Fake())
	if !ok {
		return &WebhookRegistration{Status: WebhookNoPublicURL}
	}
	out := &WebhookRegistration{URL: endpoint, Status: WebhookFailed}
	wctx, cancel := context.WithTimeout(ctx, webhookRegisterTimeout)
	defer cancel()
	existing, err := api.GetWebhook(wctx)
	switch {
	case graphkit.CodeOf(err) == graphkit.CodeNotFound:
	case err != nil:
		logUpstream("connection.webhook.get", err)
		return out
	case existing != nil && strings.TrimSpace(existing.URL) != "" && !sameEndpoint(existing.URL, endpoint):
		out.Status, out.ExistingURL = WebhookElsewhere, existing.URL
		return out
	}
	got, err := api.PutWebhook(wctx, endpoint, []string{"*"}, "warmbly-webhook-"+uuid.NewString())
	if err != nil {
		logUpstream("connection.webhook.put", err)
		return out
	}
	if got == nil || got.Secret == nil || strings.TrimSpace(*got.Secret) == "" {
		return out
	}
	secret := strings.TrimSpace(*got.Secret)
	if secret != cfg.WebhookSecret {
		// The secret in use keeps verifying through the switch, as with one typed in.
		if stored != nil && stored.WebhookSecret != "" && cfg.WebhookSecret == stored.WebhookSecret {
			at := s.now()
			cfg.WebhookSecretPrevious, cfg.WebhookSecretRotatedAt = stored.WebhookSecret, &at
		}
		cfg.WebhookSecret = secret
	}
	out.Status = WebhookRegistered
	return out
}

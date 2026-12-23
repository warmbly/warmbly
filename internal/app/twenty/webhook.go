package twenty

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"

	"github.com/warmbly/warmbly/internal/models"
)

// WebhookPath is where Twenty delivers connection-scoped workspace webhooks.
const WebhookPath = "/api/v1/integrations/twenty/webhooks/"

var webhookOperations = []string{
	"person.created", "person.updated", "person.deleted",
	"company.created", "company.updated", "company.deleted",
	"opportunity.created", "opportunity.updated", "opportunity.deleted",
	"task.created", "task.updated", "task.deleted",
	"note.created", "note.updated", "note.deleted",
	"taskTarget.created", "taskTarget.deleted",
	"noteTarget.created", "noteTarget.deleted",
}

const webhookMaxSkew = 5 * time.Minute

type nonceCache struct {
	mu   sync.Mutex
	seen map[string]time.Time
}

var recentWebhookNonces = &nonceCache{seen: map[string]time.Time{}}

func (n *nonceCache) accept(nonce string, now time.Time) bool {
	if nonce == "" {
		return true
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if exp, ok := n.seen[nonce]; ok && exp.After(now) {
		return false
	}
	if len(n.seen) >= 4096 {
		for k, exp := range n.seen {
			if !exp.After(now) {
				delete(n.seen, k)
			}
		}
		if len(n.seen) >= 4096 {
			// Evict arbitrary entries when all cached nonces are still within TTL.
			for k := range n.seen {
				delete(n.seen, k)
				if len(n.seen) < 4096 {
					break
				}
			}
		}
	}
	n.seen[nonce] = now.Add(webhookMaxSkew * 2)
	return true
}

func (s *Service) hookURL(connID uuid.UUID) string {
	base := strings.TrimRight(strings.TrimSpace(s.d.PublicURL), "/")
	if !strings.HasPrefix(base, "https://") || connID == uuid.Nil {
		return ""
	}
	return base + WebhookPath + connID.String()
}

type connectionOrgLookup interface {
	ConnectionOrgByID(ctx context.Context, provider models.IntegrationProvider, id uuid.UUID) (uuid.UUID, error)
}

func (s *Service) resolveWebhookOrg(ctx context.Context, connID uuid.UUID) uuid.UUID {
	if s == nil || connID == uuid.Nil {
		return uuid.Nil
	}
	if l, ok := s.d.Connections.(connectionOrgLookup); ok {
		if orgID, err := l.ConnectionOrgByID(ctx, models.IntegrationTwenty, connID); err == nil && orgID != uuid.Nil {
			return orgID
		}
	}
	if l, ok := s.d.Repo.(connectionOrgLookup); ok {
		if orgID, err := l.ConnectionOrgByID(ctx, models.IntegrationTwenty, connID); err == nil && orgID != uuid.Nil {
			return orgID
		}
	}
	if s.d.Repo != nil {
		if orgID, err := s.d.Repo.OrgForConnection(ctx, provider, connID); err == nil && orgID != uuid.Nil {
			return orgID
		}
	}
	return uuid.Nil
}

func (s *Service) hookSecret(ctx context.Context, orgID, connID uuid.UUID) string {
	if s == nil || s.d.Connections == nil || connID == uuid.Nil {
		return ""
	}
	if orgID == uuid.Nil {
		orgID = s.resolveWebhookOrg(ctx, connID)
	}
	if orgID == uuid.Nil {
		return ""
	}
	cfg, conn, err := s.d.Connections.ConnectionConfig(ctx, orgID, connID)
	if err != nil || conn == nil || conn.OrganizationID != orgID || conn.Provider != models.IntegrationTwenty {
		return ""
	}
	secret, _ := cfg["webhook_secret"].(string)
	return strings.TrimSpace(secret)
}

// EnsureWebhooksForOrg resolves the workspace's active Twenty connection and
// registers Warmbly's webhook when Twenty is the active CRM or the target just reconnected.
func (s *Service) EnsureWebhooksForOrg(ctx context.Context, orgID, connID uuid.UUID) {
	_ = s.EnsureWebhooksForOrgSync(ctx, orgID, connID, false)
}

// EnsureWebhooksForOrgSync registers or replaces Warmbly's workspace webhook on
// the active Twenty connection and returns an error if remote registration fails.
// When Twenty is not the active CRM or PublicURL is not HTTPS, it returns nil.
func (s *Service) EnsureWebhooksForOrgSync(ctx context.Context, orgID, connID uuid.UUID, forceSecretUpdate bool) error {
	if s == nil || s.d.Repo == nil || orgID == uuid.Nil || connID == uuid.Nil {
		return nil
	}
	settings, err := s.d.Repo.GetSettings(ctx, orgID)
	if err != nil {
		if forceSecretUpdate {
			return err
		}
		return nil
	}
	if settings == nil || settings.Provider != provider || settings.ConnectionID == nil || *settings.ConnectionID != connID {
		return nil
	}
	target, err := s.d.Repo.GetTwentyTarget(ctx, orgID)
	if err != nil {
		if forceSecretUpdate {
			return err
		}
		return nil
	}
	if target == nil || target.State != models.TwentyTargetActive || target.ConnectionID == nil || *target.ConnectionID != connID {
		return nil
	}
	client, xerr := s.clientWithTarget(ctx, orgID, connID, target)
	if xerr != nil {
		return xerr
	}
	return s.ensureWebhooks(ctx, orgID, connID, client, forceSecretUpdate)
}

// EnsureWebhooks registers Warmbly's workspace webhook on the Twenty connection
// when PublicURL is HTTPS and a webhook signing key is configured.
func (s *Service) EnsureWebhooks(ctx context.Context, orgID, connID uuid.UUID, client *Client) {
	_ = s.ensureWebhooks(ctx, orgID, connID, client, false)
}

func (s *Service) ensureWebhooks(ctx context.Context, orgID, connID uuid.UUID, client *Client, forceSecretUpdate bool) error {
	if s == nil || client == nil || connID == uuid.Nil {
		return nil
	}
	targetURL := s.hookURL(connID)
	if targetURL == "" {
		_ = s.d.Repo.SetCursor(ctx, orgID, provider, "webhooks", nil,
			"Instant updates need this instance reachable over HTTPS. Warmbly checks Twenty every few minutes instead.")
		return nil
	}
	existing, err := client.ListWebhooks(ctx)
	if err != nil {
		log.Warn().Err(err).Str("org_id", orgID.String()).Msg("twenty: list webhooks failed")
		return err
	}
	wantSecret := s.hookSecret(ctx, orgID, connID)
	if wantSecret == "" {
		return nil
	}
	roles, rerr := client.ListRoles(ctx)
	if rerr != nil {
		log.Warn().Err(rerr).Str("org_id", orgID.String()).Msg("twenty: list roles failed")
		return rerr
	}
	if len(roles) == 0 {
		return errors.New("twenty: no workspace roles available for webhook registration")
	}
	roleID := roles[0].ID
	for _, r := range roles {
		if strings.EqualFold(strings.TrimSpace(r.Label), "Admin") {
			roleID = r.ID
			break
		}
	}

	var matches []Webhook
	for _, w := range existing {
		if w.TargetURL == targetURL {
			matches = append(matches, w)
		}
	}
	payload := WebhookCreate{
		TargetURL:   targetURL,
		Operations:  webhookOperations,
		Description: "Warmbly CRM sync",
		Secret:      wantSecret,
		RoleID:      &roleID,
	}
	if len(matches) > 0 {
		primary := matches[0]
		if (!forceSecretUpdate && primary.Secret == "") || primary.Secret == wantSecret {
			now := time.Now().UTC()
			_ = s.d.Repo.SetCursor(ctx, orgID, provider, "webhooks", &now, "")
			return nil
		}
		if _, uerr := client.UpdateWebhook(ctx, primary.ID, payload); uerr == nil {
			for _, dup := range matches[1:] {
				_ = client.DeleteWebhook(ctx, dup.ID)
			}
			now := time.Now().UTC()
			_ = s.d.Repo.SetCursor(ctx, orgID, provider, "webhooks", &now, "")
			return nil
		}
	}

	// Create the replacement webhook before removing stale hooks so a create
	// failure never leaves the workspace without a webhook.
	if _, err := client.CreateWebhook(ctx, payload); err != nil {
		log.Warn().Err(err).Str("org_id", orgID.String()).Msg("twenty: create webhook failed")
		return err
	}
	for _, old := range matches {
		if derr := client.DeleteWebhook(ctx, old.ID); derr != nil {
			log.Warn().Err(derr).Str("org_id", orgID.String()).Msg("twenty: delete old webhook after rotation failed")
		}
	}
	now := time.Now().UTC()
	_ = s.d.Repo.SetCursor(ctx, orgID, provider, "webhooks", &now, "")
	return nil
}

func (s *Service) connectionActive(ctx context.Context, orgID, connID uuid.UUID) bool {
	if s == nil || s.d.Repo == nil {
		return false
	}
	settings, err := s.d.Repo.GetSettings(ctx, orgID)
	if err != nil {
		// Fail closed on lookup errors so we never delete an active webhook.
		return true
	}
	if settings != nil && settings.Provider == provider && settings.ConnectionID != nil && *settings.ConnectionID == connID {
		target, terr := s.d.Repo.GetTwentyTarget(ctx, orgID)
		if terr != nil || (target != nil && target.State == models.TwentyTargetActive) {
			return true
		}
	}
	return false
}

// Left removes Warmbly's webhook from the Twenty workspace when switching away
// or disconnecting.
func (s *Service) Left(ctx context.Context, orgID, connID uuid.UUID) {
	if s == nil || connID == uuid.Nil {
		return
	}
	s.Forget(orgID)
	if s.connectionActive(ctx, orgID, connID) {
		return
	}
	targetURL := s.hookURL(connID)
	if targetURL == "" {
		return
	}
	client, xerr := s.client(ctx, orgID, connID)
	if xerr != nil {
		return
	}
	hooks, err := client.ListWebhooks(ctx)
	if err != nil {
		return
	}
	for _, w := range hooks {
		if w.TargetURL == targetURL {
			if s.connectionActive(ctx, orgID, connID) {
				return
			}
			_ = client.DeleteWebhook(ctx, w.ID)
		}
	}
}

// VerifyWebhook validates Twenty's X-Twenty-Webhook-Signature, timestamp skew,
// and replay nonce.
func (s *Service) VerifyWebhook(ctx context.Context, connID uuid.UUID, tsHeader, sigHeader, nonceHeader string, rawBody []byte) bool {
	secret := s.hookSecret(ctx, uuid.Nil, connID)
	if secret == "" || tsHeader == "" || sigHeader == "" {
		return false
	}
	tsVal, err := strconv.ParseInt(strings.TrimSpace(tsHeader), 10, 64)
	if err != nil {
		return false
	}
	var sentAt time.Time
	if tsVal > 1_000_000_000_000 {
		sentAt = time.UnixMilli(tsVal)
	} else {
		sentAt = time.Unix(tsVal, 0)
	}
	now := time.Now()
	if now.Sub(sentAt).Abs() > webhookMaxSkew {
		return false
	}
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(strings.TrimSpace(tsHeader) + ":" + string(rawBody)))
	expected := hex.EncodeToString(mac.Sum(nil))
	sig := strings.ToLower(strings.TrimSpace(sigHeader))
	sig = strings.TrimPrefix(sig, "sha256=")
	if !hmac.Equal([]byte(sig), []byte(expected)) {
		return false
	}
	nonce := strings.TrimSpace(nonceHeader)
	if nonce == "" {
		sum := sha256.Sum256([]byte(strings.TrimSpace(tsHeader) + ":" + string(rawBody)))
		nonce = "body:" + hex.EncodeToString(sum[:16])
	}
	if !s.acceptWebhookNonce(connID, nonce, now) {
		return false
	}
	return true
}

func (s *Service) acceptWebhookNonce(connID uuid.UUID, nonce string, now time.Time) bool {
	key := connID.String() + ":" + nonce
	if s != nil && s.d.Cache != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		ok, err := s.d.Cache.SetNX(ctx, "twenty:wh:nonce:"+key, "1", webhookMaxSkew*2).Result()
		if err == nil {
			return ok
		}
	}
	return recentWebhookNonces.accept(key, now)
}

type webhookPayload struct {
	EventName      string `json:"eventName"`
	ObjectMetadata struct {
		NameSingular string `json:"nameSingular"`
	} `json:"objectMetadata"`
	Record struct {
		ID string `json:"id"`
	} `json:"record"`
}

// HandleWebhook turns a verified Twenty delivery into a targeted refresh job.
// Returning live=false tells the handler to answer 410 Gone so Twenty retires
// the webhook.
func (s *Service) HandleWebhook(ctx context.Context, connID uuid.UUID, body []byte) (bool, error) {
	orgID, err := s.d.Repo.OrgForConnection(ctx, provider, connID)
	if err != nil {
		return true, err
	}
	if orgID == uuid.Nil {
		return false, nil
	}
	var ev webhookPayload
	if err := json.Unmarshal(body, &ev); err != nil {
		return true, fmt.Errorf("decode twenty webhook: %w", err)
	}
	objectType := strings.TrimSpace(ev.ObjectMetadata.NameSingular)
	if objectType == "" && ev.EventName != "" {
		objectType, _, _ = strings.Cut(ev.EventName, ".")
	}
	if objectType == "" || ev.Record.ID == "" {
		return true, nil
	}
	dedupePrefix := "twenty:refresh:"
	if strings.HasSuffix(ev.EventName, ".deleted") {
		dedupePrefix = "twenty:delete:"
	}
	if err := s.d.Repo.EnqueueJob(ctx, &models.CRMSyncJob{
		OrganizationID: orgID,
		Provider:       provider,
		Kind:           models.CRMJobRefreshObject,
		DedupeKey:      dedupePrefix + objectType + ":" + ev.Record.ID,
		Subject:        objectType + " " + ev.Record.ID,
		Payload:        map[string]any{"object_type": objectType, "external_id": ev.Record.ID, "event": ev.EventName},
	}); err != nil {
		return true, err
	}
	return true, nil
}

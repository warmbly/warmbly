package integration

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/twenty"
	"github.com/warmbly/warmbly/internal/models"
)

// PushContact is the generic, contact-agnostic record the synchronous push
// action upserts into a connected CRM. The handler maps domain contacts onto
// this shape so the integration service stays decoupled from the contacts
// package.
type PushContact struct {
	ID               uuid.UUID `json:"id"`
	Email            string    `json:"email"`
	AdditionalEmails []string  `json:"additional_emails,omitempty"`
	FirstName        string    `json:"first_name"`
	LastName         string    `json:"last_name"`
	Company          string    `json:"company"`
	Phone            string    `json:"phone"`
}

// PushRecordResult is the per-record outcome returned to the dashboard so it can
// show exactly which contacts synced and which failed.
type PushRecordResult struct {
	ContactID uuid.UUID `json:"contact_id"`
	Email     string    `json:"email"`
	OK        bool      `json:"ok"`
	Error     string    `json:"error,omitempty"`
}

// PushResult is the aggregate outcome of a push.
type PushResult struct {
	Provider string             `json:"provider"`
	Pushed   int                `json:"pushed"`
	Failed   int                `json:"failed"`
	Results  []PushRecordResult `json:"results"`
}

// ErrPushUnsupported is returned when a push is requested against a provider
// that has no contact-upsert handler.
var ErrPushUnsupported = errors.New("this integration does not support pushing contacts")

// ErrPushReauth is returned when the connection's token can't be refreshed; the
// user must reconnect before pushing. The connection is already flipped to
// reauth_required by the token path.
var ErrPushReauth = errors.New("this integration needs to be reconnected before you can push")

// PushContacts upserts a batch of contacts into a connected CRM on demand. It is
// idempotent at the provider level (every CRM upsert is keyed by email), so
// retries and repeated pushes are naturally safe and the endpoint needs no
// Idempotency-Key bookkeeping. Failures are reported per record rather than
// aborting the batch, and a sync run records the outcome for observability.
func (s *service) PushContacts(ctx context.Context, orgID, connID uuid.UUID, contacts []PushContact) (*PushResult, error) {
	conn, err := s.repo.GetConnectionByID(ctx, orgID, connID)
	if err != nil {
		return nil, err
	}
	if conn == nil {
		return nil, errors.New("connection not found")
	}
	if !providerSupportsPush(conn.Provider) {
		return nil, ErrPushUnsupported
	}
	if conn.Status != models.IntegrationStatusConnected && conn.Status != models.IntegrationStatusDegraded {
		return nil, fmt.Errorf("connection is not usable (status: %s)", conn.Status)
	}
	// Salesforce pushes go through the native sync: Lead or Contact matching,
	// the connection's field rules, and a link the contact keeps.
	if conn.Provider == models.IntegrationSalesforce && s.salesforce != nil {
		return s.salesforce.PushContacts(ctx, orgID, connID, contacts)
	}
	if conn.Provider == models.IntegrationTwenty {
		return s.pushTwentyContacts(ctx, orgID, connID, contacts)
	}

	sec, err := s.repo.GetConnectionSecrets(ctx, connID)
	if err != nil {
		return nil, err
	}
	if sec == nil {
		return nil, errors.New("connection secrets not found")
	}

	// Resolve auth once for the whole batch.
	var token, apiKey string
	switch conn.Provider {
	case models.IntegrationClose:
		cfg, cerr := s.openConfig(ctx, sec)
		if cerr != nil {
			return nil, fmt.Errorf("decrypt config: %w", cerr)
		}
		apiKey = stringFromMap(cfg, "api_key", "api_token")
		if apiKey == "" {
			return nil, errors.New("no close api key configured")
		}
	default: // OAuth CRMs: hubspot, pipedrive
		tok, terr := s.accessTokenFor(ctx, sec)
		if terr != nil {
			return nil, ErrPushReauth
		}
		token = tok
	}

	// Resolve the connection's effective field map once for the whole batch — it
	// is the same for every contact, so the push respects the user's configured
	// mapping instead of a fixed shape.
	object := defaultObject(conn.Provider)
	mapRows, _ := s.repo.ListFieldMappings(ctx, orgID, connID)
	fieldMap := effectiveFieldMap(conn.Provider, object, mapRows, "", nil)

	run := &models.IntegrationSyncRun{
		ConnectionID:   connID,
		OrganizationID: orgID,
		Kind:           "manual_push",
		Detail:         fmt.Sprintf("push %d contact(s) to %s", len(contacts), conn.Provider),
	}
	_ = s.repo.CreateSyncRun(ctx, run)

	result := &PushResult{Provider: string(conn.Provider), Results: make([]PushRecordResult, 0, len(contacts))}
	var lastErr error
	for _, ct := range contacts {
		rr := PushRecordResult{ContactID: ct.ID, Email: ct.Email, OK: true}
		if strings.TrimSpace(ct.Email) == "" {
			rr.OK = false
			rr.Error = "contact has no email"
			result.Failed++
			result.Results = append(result.Results, rr)
			continue
		}
		props := projectFields(fieldMap, contactSource(ct))
		var aerr error
		switch conn.Provider {
		case models.IntegrationHubSpot:
			aerr = hubspotUpsertContact(ctx, token, ct.Email, props, "Synced from Warmbly")
		case models.IntegrationPipedrive:
			aerr = pipedriveUpsertPerson(ctx, pipedriveBase(conn), token, ct.Email, props)
		case models.IntegrationClose:
			aerr = closeUpsertLead(ctx, apiKey, ct.Email, props)
		default:
			aerr = ErrPushUnsupported
		}
		if aerr != nil {
			rr.OK = false
			rr.Error = truncate(aerr.Error(), 240)
			lastErr = aerr
			result.Failed++
		} else {
			result.Pushed++
		}
		result.Results = append(result.Results, rr)
	}

	// Record the outcome on the sync run + connection health.
	switch {
	case result.Failed == 0:
		_ = s.repo.FinishSyncRun(ctx, run.ID, "success", "", result.Pushed)
		_ = s.repo.SetConnectionStatus(ctx, connID, models.IntegrationStatusConnected, models.IntegrationHealthHealthy, "")
	default:
		status := "error"
		if result.Pushed > 0 {
			status = "partial"
		}
		_ = s.repo.FinishSyncRun(ctx, run.ID, status, fmt.Sprintf("%d ok, %d failed", result.Pushed, result.Failed), result.Pushed)
		// Only degrade health when nothing landed — a partial batch (e.g. a few
		// contacts missing emails) shouldn't trip a connection-health alert.
		if result.Pushed == 0 && lastErr != nil {
			_ = s.repo.SetConnectionStatus(ctx, connID, models.IntegrationStatusConnected, models.IntegrationHealthDegraded, truncate(lastErr.Error(), 240))
		}
	}
	return result, nil
}

func (s *service) pushTwentyContacts(ctx context.Context, orgID, connID uuid.UUID, contacts []PushContact) (*PushResult, error) {
	if s.twentyPeople == nil {
		return nil, ErrPushUnsupported
	}
	run := &models.IntegrationSyncRun{
		ConnectionID:   connID,
		OrganizationID: orgID,
		Kind:           "manual_push",
		Detail:         fmt.Sprintf("push %d contact(s) to %s", len(contacts), models.IntegrationTwenty),
	}
	_ = s.repo.CreateSyncRun(ctx, run)

	result := &PushResult{Provider: string(models.IntegrationTwenty), Results: make([]PushRecordResult, 0, len(contacts))}
	var lastProviderErr error
	for _, contact := range contacts {
		row := PushRecordResult{ContactID: contact.ID, Email: contact.Email, OK: true}
		projection := twenty.ContactProjection{
			LocalID: contact.ID, PrimaryEmail: contact.Email,
			AdditionalEmails: append([]string(nil), contact.AdditionalEmails...),
		}
		if strings.TrimSpace(contact.FirstName) != "" {
			value := strings.TrimSpace(contact.FirstName)
			projection.FirstName = &value
		}
		if strings.TrimSpace(contact.LastName) != "" {
			value := strings.TrimSpace(contact.LastName)
			projection.LastName = &value
		}
		if strings.TrimSpace(contact.Phone) != "" {
			value := strings.TrimSpace(contact.Phone)
			projection.Phone = &value
		}
		if strings.TrimSpace(contact.Email) == "" || contact.ID == uuid.Nil {
			row.OK = false
			row.Error = "contact id and email are required"
		} else if _, err := s.twentyPeople.PushContact(ctx, orgID, connID, projection); err != nil {
			row.OK = false
			row.Error = truncate(err.Error(), 240)
			lastProviderErr = err
		}
		if row.OK {
			result.Pushed++
		} else {
			result.Failed++
		}
		result.Results = append(result.Results, row)
	}

	switch {
	case result.Failed == 0:
		_ = s.repo.FinishSyncRun(ctx, run.ID, "success", "", result.Pushed)
		_ = s.repo.SetConnectionStatus(ctx, connID, models.IntegrationStatusConnected, models.IntegrationHealthHealthy, "")
	default:
		status := "error"
		if result.Pushed > 0 {
			status = "partial"
		}
		_ = s.repo.FinishSyncRun(ctx, run.ID, status, fmt.Sprintf("%d ok, %d failed", result.Pushed, result.Failed), result.Pushed)
		if result.Pushed == 0 && lastProviderErr != nil {
			_ = s.repo.SetConnectionStatus(ctx, connID, models.IntegrationStatusConnected, models.IntegrationHealthDegraded, truncate(lastProviderErr.Error(), 240))
		}
	}
	return result, nil
}

// ListFieldMappings returns every field mapping for a connection.
func (s *service) ListFieldMappings(ctx context.Context, orgID, connID uuid.UUID) ([]models.IntegrationFieldMapping, error) {
	return s.repo.ListFieldMappings(ctx, orgID, connID)
}

// ReplaceFieldMappings swaps the connection-default push map for one object
// (defaulting the object to the provider's primary object when unspecified).
func (s *service) ReplaceFieldMappings(ctx context.Context, orgID, connID uuid.UUID, object string, mappings []models.IntegrationFieldMapping) error {
	conn, err := s.repo.GetConnectionByID(ctx, orgID, connID)
	if err != nil {
		return err
	}
	if conn == nil {
		return errors.New("connection not found")
	}
	if conn.Provider == models.IntegrationTwenty && len(mappings) > 0 {
		return errors.New("field mappings are not supported for Twenty connections")
	}
	if object == "" {
		object = defaultObject(conn.Provider)
	}
	return s.repo.ReplaceConnectionFieldMappings(ctx, orgID, connID, object, mappings)
}

// UpdateConnectionConfig persists the onboarding/capability snapshot + direction.
func (s *service) UpdateConnectionConfig(ctx context.Context, orgID, connID uuid.UUID, configCapabilities map[string]any, syncDirection string) (*models.IntegrationConnection, error) {
	conn, err := s.repo.GetConnectionByID(ctx, orgID, connID)
	if err != nil {
		return nil, err
	}
	if conn == nil {
		return nil, errors.New("connection not found")
	}
	switch models.SyncDirection(syncDirection) {
	case models.SyncDirectionPush, models.SyncDirectionPull, models.SyncDirectionBoth:
	case "":
		syncDirection = conn.SyncDirection
		if syncDirection == "" {
			syncDirection = string(models.SyncDirectionPush)
		}
	default:
		return nil, fmt.Errorf("invalid sync direction %q", syncDirection)
	}
	// The signing secret is server-held and never sent to the dashboard, so a
	// save carries the stored one over and ignores any value in the request.
	next := make(map[string]any, len(configCapabilities)+1)
	for k, v := range configCapabilities {
		if k != models.ConfigCapabilitiesSigningSecret {
			next[k] = v
		}
	}
	if stored := configString(conn.ConfigCapabilities, models.ConfigCapabilitiesSigningSecret); stored != "" {
		next[models.ConfigCapabilitiesSigningSecret] = stored
	}
	// Salesforce sync settings are written only through their own validated
	// endpoint, so a generic config save carries the stored ones over.
	if conn.Provider == models.IntegrationSalesforce {
		delete(next, "salesforce")
		var stored map[string]json.RawMessage
		if json.Unmarshal(conn.ConfigCapabilities, &stored) == nil {
			if v, ok := stored["salesforce"]; ok {
				next["salesforce"] = v
			}
		}
	}
	raw, err := json.Marshal(next)
	if err != nil {
		return nil, err
	}
	if err := s.repo.UpdateConnectionConfig(ctx, orgID, connID, raw, syncDirection); err != nil {
		return nil, err
	}
	return s.repo.GetConnectionByID(ctx, orgID, connID)
}

// providerSupportsPush reports whether a provider can be a push target, reading
// the same catalog metadata the dashboard uses to render the action.
func providerSupportsPush(p models.IntegrationProvider) bool {
	for _, e := range Catalog() {
		if e.Provider == p {
			return e.SupportsPush
		}
	}
	return false
}

// contactSource normalizes a PushContact into the Warmbly source vocabulary the
// field map projects from.
func contactSource(ct PushContact) map[string]any {
	return map[string]any{
		"email":             ct.Email,
		"additional_emails": ct.AdditionalEmails,
		"first_name":        ct.FirstName,
		"last_name":         ct.LastName,
		"company":           ct.Company,
		"phone":             ct.Phone,
		"name":              strings.TrimSpace(ct.FirstName + " " + ct.LastName),
	}
}

// SetConfigKey replaces one key of a connection's config_capabilities, leaving
// the rest as stored. Used by provider settings that validate themselves.
func (s *service) SetConfigKey(ctx context.Context, orgID, connID uuid.UUID, key string, value any) error {
	conn, err := s.repo.GetConnectionByID(ctx, orgID, connID)
	if err != nil {
		return err
	}
	if conn == nil {
		return errors.New("connection not found")
	}
	cc := map[string]any{}
	if len(conn.ConfigCapabilities) > 0 {
		_ = json.Unmarshal(conn.ConfigCapabilities, &cc)
	}
	cc[key] = value
	raw, err := json.Marshal(cc)
	if err != nil {
		return err
	}
	dir := conn.SyncDirection
	if dir == "" {
		dir = string(models.SyncDirectionPush)
	}
	return s.repo.UpdateConnectionConfig(ctx, orgID, connID, raw, dir)
}

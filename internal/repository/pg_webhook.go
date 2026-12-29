package repository

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/warmbly/warmbly/internal/pkg/encrypt"

	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/legacysecret"
)

// WebhookRepository persists webhook endpoints and per-attempt delivery
// records. The dispatcher polls due deliveries from this repo.
// Not-found sentinels, so a caller can tell a missing row from a failed query.
var (
	ErrWebhookEndpointNotFound = errors.New("webhook endpoint not found")
	ErrWebhookDeliveryNotFound = errors.New("webhook delivery not found")
	ErrWebhookDeliveryPaused   = errors.New("webhook delivery paused")
)

type WebhookRepository interface {
	// Endpoints
	CreateEndpoint(ctx context.Context, endpoint *models.WebhookEndpoint, secret, verificationToken string) error
	UpdateEndpoint(ctx context.Context, endpoint *models.WebhookEndpoint) error
	RotateSecret(ctx context.Context, orgID, endpointID uuid.UUID, newSecret string) error
	DeleteEndpoint(ctx context.Context, orgID, endpointID uuid.UUID, grantID *uuid.UUID) error
	GetEndpoint(ctx context.Context, orgID, endpointID uuid.UUID) (*models.WebhookEndpoint, error)
	GetEndpointByID(ctx context.Context, endpointID uuid.UUID) (*models.WebhookEndpoint, error)
	GetDeliveryTarget(ctx context.Context, d *models.WebhookDelivery, endpoint *models.WebhookEndpoint, challenge string) (*WebhookDeliveryTarget, error)
	ListEndpointsForOrg(ctx context.Context, orgID uuid.UUID) ([]models.WebhookEndpoint, error)
	// MatchingEndpoints returns enabled+verified endpoints for the org that
	// subscribe to the given event type. Firehose events match only when listed
	// explicitly (never via the empty-filter wildcard).
	MatchingEndpoints(ctx context.Context, orgID uuid.UUID, eventType models.WebhookEventType) ([]models.WebhookEndpoint, error)

	// App-materialized endpoints (OAuth app-level webhook subscriptions). One row
	// per (app, org); reconciliation upserts them from the app config + grants.
	UpsertAppEndpoint(ctx context.Context, orgID, appID uuid.UUID, url, secret string, eventTypes []string) error
	DeleteAppEndpointsExcept(ctx context.Context, appID uuid.UUID, keepOrgIDs []uuid.UUID) error
	ListEndpointsByApp(ctx context.Context, appID uuid.UUID) ([]models.WebhookEndpoint, error)
	// ListDeliveriesByApp is the app-developer delivery log: deliveries across all
	// of the app's materialized endpoints (every org that authorized it).
	ListDeliveriesByApp(ctx context.Context, appID uuid.UUID, filter models.WebhookDeliveryFilter) ([]models.WebhookDelivery, bool, error)

	// Verification + ownership / auto-disable bookkeeping.
	ArmVerification(ctx context.Context, orgID, endpointID uuid.UUID, token string, grantID *uuid.UUID) error
	MarkVerified(ctx context.Context, d *models.WebhookDelivery, challenge string, ownershipConfirmed bool) error
	GetVerificationToken(ctx context.Context, endpointID uuid.UUID) (string, error)
	DisableEndpoint(ctx context.Context, d *models.WebhookDelivery, challenge, reason string, firstFailure *time.Time) (bool, error)

	// Deliveries
	EnqueueDelivery(ctx context.Context, delivery *models.WebhookDelivery) error
	ClaimDueDeliveries(ctx context.Context, limit int) ([]models.WebhookDelivery, error)
	// ReclaimStuckDeliveries re-queues deliveries left in_flight past the lease
	// (a worker that crashed after claiming but before settling). Returns count.
	ReclaimStuckDeliveries(ctx context.Context, olderThan time.Duration) (int64, error)
	MarkDelivered(ctx context.Context, d *models.WebhookDelivery, responseStatus int) error
	MarkRetry(ctx context.Context, d *models.WebhookDelivery, nextAttemptAt time.Time, responseStatus *int, errorReason string, bodyExcerpt string) error
	MarkAbandoned(ctx context.Context, d *models.WebhookDelivery, errorReason string) error
	DeferDelivery(ctx context.Context, d *models.WebhookDelivery, nextAttemptAt time.Time) error
	GetDelivery(ctx context.Context, orgID, deliveryID uuid.UUID) (*models.WebhookDelivery, error)
	// RedeliverDelivery re-arms an existing delivery row (same event_id) for a
	// fresh attempt cycle. Avoids the UNIQUE(endpoint_id,event_id) conflict that
	// a new insert would hit.
	RedeliverDelivery(ctx context.Context, orgID, deliveryID uuid.UUID) error
	ListDeliveries(ctx context.Context, orgID uuid.UUID, filter models.WebhookDeliveryFilter) ([]models.WebhookDelivery, bool, error)

	UpdateEndpointHealthOnSuccess(ctx context.Context, d *models.WebhookDelivery, challenge string) error
	// UpdateEndpointHealthOnFailure bumps failure counters and stamps
	// first_failure_at when a healthy endpoint starts failing. Returns the new
	// consecutive-failure count and the streak start so the worker can decide
	// whether to auto-disable.
	UpdateEndpointHealthOnFailure(ctx context.Context, d *models.WebhookDelivery, challenge, reason string) (int, *time.Time, error)

	// Throttle-drop rollup (one upsert per minute-window-trip; flood-safe).
	RecordEventDrop(ctx context.Context, orgID uuid.UUID, eventType models.WebhookEventType) error
	ListEventDrops(ctx context.Context, orgID uuid.UUID, since time.Time) ([]models.WebhookEventDrop, error)
}

type webhookRepository struct {
	db *pgxpool.Pool
	// enc seals the endpoint signing secret at rest under the instance key
	// (CREDENTIALS_ENCRYPTION_KEY). The secret is what a receiver uses to
	// prove a delivery came from us, so a read-only copy of the database was
	// enough to forge one. Nil is tolerated so a deployment without the key
	// keeps booting; rows are then read and written in the clear exactly as
	// before, which is the pre-existing behaviour rather than a new failure.
	enc *encrypt.Encrypter
}

func NewWebhookRepository(db *pgxpool.Pool) WebhookRepository {
	return &webhookRepository{db: db}
}

// NewWebhookRepositorySealed is NewWebhookRepository with secret sealing on.
func NewWebhookRepositorySealed(db *pgxpool.Pool, enc *encrypt.Encrypter) WebhookRepository {
	return &webhookRepository{db: db, enc: enc}
}

// errNoCredentialKey refuses to store a signing secret that could not be sealed.
var errNoCredentialKey = errors.New("CREDENTIALS_ENCRYPTION_KEY is not set, so a signing secret cannot be stored")

// sealSecret encrypts a signing secret for storage, and refuses without the instance key.
func (r *webhookRepository) sealSecret(plain string) (string, error) {
	if plain == "" {
		return plain, nil
	}
	if r.enc == nil {
		return "", errNoCredentialKey
	}
	return r.enc.Encrypt(plain)
}

// openSecret returns the plaintext signing secret, reporting whether the row
// was still in the pre-sealing plaintext format.
//
// Rows written before sealing hold a "whsec_"-prefixed token, which is not
// valid hex, so a decrypt failure identifies a legacy row rather than
// corruption. Those are returned as they are: the alternative is breaking every
// webhook that already works.
func (r *webhookRepository) openSecret(stored string) (string, bool) {
	if r.enc == nil || stored == "" {
		return stored, false
	}
	if plain, err := r.enc.Decrypt(stored); err == nil {
		return plain, false
	}
	// Only a plaintext token is legacy; anything else is ciphertext under another key.
	if strings.HasPrefix(stored, "whsec_") {
		return stored, true
	}
	return "", false
}

// endpointCols is the shared column projection so every read scans identically.
const endpointCols = `id, organization_id, url, description, event_types, enabled,
	last_success_at, last_failure_at, last_failure_reason, consecutive_failures,
	COALESCE(oauth_application_id, (SELECT application_id FROM oauth_access_grants g
	    WHERE g.id = webhook_endpoints.oauth_grant_id AND g.organization_id = webhook_endpoints.organization_id)),
	oauth_grant_id, created_by, verified_at, ownership_confirmed,
	auto_disabled_at, disabled_reason, created_at, updated_at`

func scanEndpoint(row pgx.Row, e *models.WebhookEndpoint) error {
	return row.Scan(
		&e.ID, &e.OrganizationID, &e.URL, &e.Description, &e.EventTypes, &e.Enabled,
		&e.LastSuccessAt, &e.LastFailureAt, &e.LastFailureReason, &e.ConsecutiveFailures,
		&e.OAuthApplicationID, &e.OAuthGrantID, &e.CreatedBy, &e.VerifiedAt, &e.OwnershipConfirmed,
		&e.AutoDisabledAt, &e.DisabledReason, &e.CreatedAt, &e.UpdatedAt,
	)
}

// Only the delivery worker opens a connection's sealed URL and signing secret.
type WebhookDeliveryTarget struct {
	URL    string
	Secret string
}

func (r *webhookRepository) CreateEndpoint(ctx context.Context, endpoint *models.WebhookEndpoint, secret, verificationToken string) error {
	if endpoint.ID == uuid.Nil {
		endpoint.ID = uuid.New()
	}
	endpoint.CreatedAt = time.Now().UTC()
	endpoint.UpdatedAt = endpoint.CreatedAt
	// An omitted filter is the documented "every non-firehose event", which
	// the matcher reads as an empty array; NULL is not allowed. Normalized on
	// the struct too, so the created endpoint reads back the way a later GET
	// returns it instead of echoing a null filter.
	endpoint.EventTypes = textArray(endpoint.EventTypes)

	var callbackHash []byte
	if endpoint.OAuthGrantID != nil {
		target, err := json.Marshal(WebhookDeliveryTarget{URL: endpoint.URL, Secret: secret})
		if err != nil {
			return err
		}
		secret = string(target)
		hash := sha256.Sum256([]byte(endpoint.URL))
		callbackHash = hash[:]
		endpoint.URL, _, _ = strings.Cut(endpoint.URL, "?")
	}
	sealed, serr := r.sealSecret(secret)
	if serr != nil {
		return serr
	}

	// A retry after a lost response can replace the unverified secret at the same destination.
	err := r.db.QueryRow(ctx, `
		INSERT INTO webhook_endpoints (
			id, organization_id, url, description, secret, event_types,
			enabled, oauth_application_id, oauth_grant_id, created_by, verification_token,
			created_at, updated_at, oauth_callback_hash
		) SELECT $1, $2, $3, $4, $5, $6, $7,
		    CASE WHEN $12::uuid IS NULL THEN $8::uuid END, $12, $9, $10, $11, $11, $13
		WHERE $12::uuid IS NULL OR EXISTS (
		    SELECT 1 FROM oauth_access_grants g JOIN oauth_applications a ON a.id = g.application_id
		    WHERE g.id = $12 AND g.organization_id = $2 AND g.application_id = $8 AND g.user_id = $9
		    AND a.status IN ('issuer_bound', 'workspace_bound') AND a.suspended_at IS NULL
		    AND (g.scopes = a.scopes OR (a.status = 'workspace_bound' AND (g.scopes | $14::bigint) = a.scopes))
		    AND `+grantIsLiveAs+` FOR SHARE OF g, a
		)
		ON CONFLICT (oauth_grant_id) WHERE oauth_grant_id IS NOT NULL
		DO UPDATE SET secret = EXCLUDED.secret, verification_token = EXCLUDED.verification_token,
		    description = EXCLUDED.description, event_types = EXCLUDED.event_types,
		    last_success_at = NULL, last_failure_at = NULL, last_failure_reason = NULL,
		    consecutive_failures = 0, first_failure_at = NULL, auto_disabled_at = NULL, disabled_reason = NULL,
		    enabled = EXCLUDED.enabled, updated_at = EXCLUDED.updated_at
		WHERE webhook_endpoints.organization_id = EXCLUDED.organization_id
		    AND webhook_endpoints.oauth_callback_hash = EXCLUDED.oauth_callback_hash
		    AND webhook_endpoints.verified_at IS NULL
		RETURNING id, created_at`,
		endpoint.ID, endpoint.OrganizationID, endpoint.URL, endpoint.Description,
		sealed, endpoint.EventTypes, endpoint.Enabled,
		endpoint.OAuthApplicationID, endpoint.CreatedBy, verificationToken,
		endpoint.CreatedAt, endpoint.OAuthGrantID, callbackHash, models.APIPermSendCampaigns,
	).Scan(&endpoint.ID, &endpoint.CreatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrWebhookEndpointNotFound
	}
	return err
}

// Temporary access holds return false. A retired grant returns no row.
const connectionGrantAccess = `
	SELECT ((m.role = 'owner' OR (m.access_scope = 'workspace' AND (m.permissions & needed.mask) = needed.mask))
	    ` + grantHolderNotBanned + `) AS allowed
	FROM oauth_access_grants
	JOIN organization_members m ON m.organization_id = oauth_access_grants.organization_id
	    AND m.user_id = oauth_access_grants.user_id
	CROSS JOIN LATERAL (SELECT CASE
	    WHEN application_id = @app THEN @required::smallint
	    WHEN scopes & @launch::bigint = 0 THEN @workspaceRequired::smallint
	    ELSE @workspaceWithSend::smallint END AS mask) needed
	WHERE oauth_access_grants.id = webhook_endpoints.oauth_grant_id
	AND oauth_access_grants.organization_id = webhook_endpoints.organization_id
	AND ((application_id = @app AND scopes = @scopes)
	    OR (application_id = @workspaceApp AND (scopes | @launch) = @workspaceScopes)) AND ` + grantIsLive + grantAppIsUsable

func connectionGrantArgs(args pgx.NamedArgs) pgx.NamedArgs {
	args["app"] = models.GraphKitOAuthApplicationID
	args["workspaceApp"] = models.GraphKitWorkspaceApplicationID
	args["workspaceScopes"] = models.GraphKitWorkspaceScopes
	args["workspaceRequired"] = models.RequiredMemberPermissions(models.GraphKitWorkspaceScopes&^models.APIPermSendCampaigns) | models.PermManageBilling
	args["workspaceWithSend"] = models.RequiredMemberPermissions(models.GraphKitWorkspaceScopes) | models.PermManageBilling
	args["launch"] = models.APIPermSendCampaigns
	args["scopes"] = models.GraphKitOAuthScopes
	args["required"] = models.RequiredMemberPermissions(models.GraphKitOAuthScopes)
	return args
}

// Each claim advances last_attempt_at, even when a deferral or manual retry resets the count.
const currentDeliveryClaim = `id = @delivery AND organization_id = @org AND endpoint_id = @endpoint
	AND status = 'in_flight' AND last_attempt_at = @attempt`

const claimedEndpoint = `id = @endpoint AND organization_id = @org
	AND EXISTS (SELECT 1 FROM webhook_deliveries WHERE ` + currentDeliveryClaim + `)`

func deliveryArgs(d *models.WebhookDelivery, args pgx.NamedArgs) pgx.NamedArgs {
	args["delivery"] = d.ID
	args["org"] = d.OrganizationID
	args["endpoint"] = d.EndpointID
	args["attempt"] = d.LastAttemptAt
	return args
}

func (r *webhookRepository) UpdateEndpoint(ctx context.Context, endpoint *models.WebhookEndpoint) error {
	endpoint.UpdatedAt = time.Now().UTC()
	endpoint.EventTypes = textArray(endpoint.EventTypes)
	cmd, err := r.db.Exec(ctx, `
		UPDATE webhook_endpoints
		SET url = $1, description = $2, event_types = $3, enabled = $4, updated_at = $5,
		    auto_disabled_at = CASE WHEN NOT $4 THEN auto_disabled_at END,
		    disabled_reason = CASE WHEN NOT $4 THEN disabled_reason END,
		    first_failure_at = CASE WHEN $4 AND NOT enabled THEN NULL ELSE first_failure_at END,
		    consecutive_failures = CASE WHEN $4 AND NOT enabled THEN 0 ELSE consecutive_failures END
		WHERE id = $6 AND organization_id = $7 AND oauth_grant_id IS NULL
	`,
		endpoint.URL, endpoint.Description, endpoint.EventTypes, endpoint.Enabled,
		endpoint.UpdatedAt, endpoint.ID, endpoint.OrganizationID,
	)
	if err != nil {
		return err
	}
	if cmd.RowsAffected() == 0 {
		return ErrWebhookEndpointNotFound
	}
	return nil
}

func (r *webhookRepository) RotateSecret(ctx context.Context, orgID, endpointID uuid.UUID, newSecret string) error {
	sealed, serr := r.sealSecret(newSecret)
	if serr != nil {
		return serr
	}
	cmd, err := r.db.Exec(ctx,
		`UPDATE webhook_endpoints SET secret = $1, updated_at = NOW() WHERE id = $2 AND organization_id = $3 AND oauth_grant_id IS NULL`,
		sealed, endpointID, orgID,
	)
	if err != nil {
		return err
	}
	if cmd.RowsAffected() == 0 {
		return ErrWebhookEndpointNotFound
	}
	return nil
}

func (r *webhookRepository) DeleteEndpoint(ctx context.Context, orgID, endpointID uuid.UUID, grantID *uuid.UUID) error {
	query := `DELETE FROM webhook_endpoints WHERE id = $1 AND organization_id = $2 AND oauth_grant_id IS NULL`
	args := []any{endpointID, orgID}
	if grantID != nil {
		// The transaction-local grant also identifies this delete to the rolling-upgrade guard.
		query = `WITH owner AS (
			SELECT set_config('warmbly.webhook_grant', id::text, true)::uuid AS grant_id
			FROM oauth_access_grants WHERE id = $3 AND organization_id = $2 AND application_id IN ($4, $5)
			AND ` + grantIsLive + grantHolderIsMember + grantHolderNotBanned + grantAppIsUsable + `
		)
		DELETE FROM webhook_endpoints WHERE id = $1 AND organization_id = $2
		AND oauth_grant_id = (SELECT grant_id FROM owner)`
		args = append(args, *grantID, models.GraphKitOAuthApplicationID, models.GraphKitWorkspaceApplicationID)
	}
	cmd, err := r.db.Exec(ctx, query, args...)
	if err != nil {
		return err
	}
	if cmd.RowsAffected() == 0 {
		return ErrWebhookEndpointNotFound
	}
	return nil
}

func (r *webhookRepository) GetEndpoint(ctx context.Context, orgID, endpointID uuid.UUID) (*models.WebhookEndpoint, error) {
	endpoint := &models.WebhookEndpoint{}
	err := scanEndpoint(
		r.db.QueryRow(ctx, `SELECT `+endpointCols+` FROM webhook_endpoints WHERE id = $1 AND organization_id = $2`, endpointID, orgID),
		endpoint,
	)
	if errors.Is(err, pgx.ErrNoRows) || errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return endpoint, nil
}

func (r *webhookRepository) GetEndpointByID(ctx context.Context, endpointID uuid.UUID) (*models.WebhookEndpoint, error) {
	endpoint := &models.WebhookEndpoint{}
	err := scanEndpoint(
		r.db.QueryRow(ctx, `SELECT `+endpointCols+` FROM webhook_endpoints WHERE id = $1`, endpointID),
		endpoint,
	)
	if errors.Is(err, pgx.ErrNoRows) || errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return endpoint, nil
}

func (r *webhookRepository) GetDeliveryTarget(ctx context.Context, d *models.WebhookDelivery, endpoint *models.WebhookEndpoint, challenge string) (*WebhookDeliveryTarget, error) {
	if d.EndpointID != endpoint.ID || d.OrganizationID != endpoint.OrganizationID {
		return nil, nil
	}
	var stored *string
	err := r.db.QueryRow(ctx, `
		SELECT CASE WHEN oauth_grant_id IS NULL OR (access.allowed AND (enabled OR @challenge <> '')) THEN secret END
		FROM webhook_endpoints
		LEFT JOIN LATERAL (`+connectionGrantAccess+`) access ON true
		WHERE `+claimedEndpoint+`
		AND oauth_grant_id IS NOT DISTINCT FROM @grant
		AND (oauth_grant_id IS NULL OR ((enabled OR auto_disabled_at IS NOT NULL) AND access.allowed IS NOT NULL
		    AND ((@challenge <> '' AND verification_token = @challenge) OR (@challenge = '' AND verified_at IS NOT NULL AND ownership_confirmed))))`,
		connectionGrantArgs(deliveryArgs(d, pgx.NamedArgs{"grant": endpoint.OAuthGrantID, "challenge": challenge})),
	).Scan(&stored)
	if errors.Is(err, pgx.ErrNoRows) || errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}

	if stored == nil {
		return nil, ErrWebhookDeliveryPaused
	}
	secret := *stored
	plain, legacy := r.openSecret(secret)
	if plain == "" && secret != "" {
		return nil, errors.New("webhook signing secret is unreadable under this instance's key; rotate it")
	}
	if endpoint.OAuthGrantID != nil {
		var target WebhookDeliveryTarget
		if legacy || json.Unmarshal([]byte(plain), &target) != nil || target.Secret == "" ||
			!strings.HasPrefix(target.URL, endpoint.URL+"?token=") {
			return nil, errors.New("connection callback is unavailable")
		}
		return &target, nil
	}
	if legacy {
		// Resealed on first read; a failure still returns a working secret and the next delivery retries.
		legacysecret.Read(legacysecret.WebhookSecret)
		sealed, serr := r.sealSecret(plain)
		if serr != nil {
			legacysecret.ResealFailed(legacysecret.WebhookSecret, "seal")
		} else if _, err := r.db.Exec(ctx,
			`UPDATE webhook_endpoints SET secret = $2 WHERE id = $1 AND secret = $3`,
			endpoint.ID, sealed, secret); err != nil {
			legacysecret.ResealFailed(legacysecret.WebhookSecret, "write")
		}
	}
	return &WebhookDeliveryTarget{URL: endpoint.URL, Secret: plain}, nil
}

func (r *webhookRepository) GetVerificationToken(ctx context.Context, endpointID uuid.UUID) (string, error) {
	var token string
	err := r.db.QueryRow(ctx,
		`SELECT verification_token FROM webhook_endpoints WHERE id = $1`, endpointID,
	).Scan(&token)
	if errors.Is(err, pgx.ErrNoRows) || errors.Is(err, sql.ErrNoRows) {
		return "", ErrWebhookEndpointNotFound
	}
	return token, err
}

func (r *webhookRepository) ArmVerification(ctx context.Context, orgID, endpointID uuid.UUID, token string, grantID *uuid.UUID) error {
	query := `UPDATE webhook_endpoints
		SET verification_token = @token, verified_at = NULL, ownership_confirmed = false, updated_at = NOW()
		WHERE id = @endpoint AND organization_id = @org AND oauth_grant_id IS NULL`
	args := pgx.NamedArgs{"token": token, "endpoint": endpointID, "org": orgID}
	if grantID != nil {
		// The sealed destination is immutable, so a recheck preserves its existing proof.
		query = `UPDATE webhook_endpoints SET verification_token = @token, updated_at = NOW()
			WHERE id = @endpoint AND organization_id = @org AND oauth_grant_id = @grant
			AND (enabled OR auto_disabled_at IS NOT NULL) AND (` + connectionGrantAccess + `)`
		args["grant"] = *grantID
		args = connectionGrantArgs(args)
	}
	cmd, err := r.db.Exec(ctx, query, args)
	if err != nil {
		return err
	}
	if cmd.RowsAffected() == 0 {
		return ErrWebhookEndpointNotFound
	}
	return nil
}

func (r *webhookRepository) MarkVerified(ctx context.Context, d *models.WebhookDelivery, challenge string, ownershipConfirmed bool) error {
	cmd, err := r.db.Exec(ctx, `
		UPDATE webhook_endpoints
		SET verified_at = COALESCE(verified_at, NOW()),
		    ownership_confirmed = ownership_confirmed OR @confirmed,
		    enabled = enabled OR oauth_grant_id IS NOT NULL,
		    verification_token = CASE WHEN oauth_grant_id IS NULL THEN verification_token ELSE '' END,
		    auto_disabled_at = CASE WHEN oauth_grant_id IS NULL AND NOT enabled THEN auto_disabled_at END,
		    disabled_reason = CASE WHEN oauth_grant_id IS NULL AND NOT enabled THEN disabled_reason END,
		    last_success_at = NOW(),
		    consecutive_failures = 0,
		    last_failure_reason = NULL,
		    first_failure_at = NULL,
		    updated_at = NOW()
		WHERE `+claimedEndpoint+` AND verification_token = @challenge AND @challenge <> ''
		AND (oauth_grant_id IS NULL OR (@confirmed AND (enabled OR auto_disabled_at IS NOT NULL) AND (`+connectionGrantAccess+`)))
	`, connectionGrantArgs(deliveryArgs(d, pgx.NamedArgs{"confirmed": ownershipConfirmed, "challenge": challenge})))
	if err == nil && cmd.RowsAffected() == 0 {
		return ErrWebhookEndpointNotFound
	}
	return err
}

// A successful delivery clears the streak. Domain-policy holds are independent of delivery health.
func (r *webhookRepository) DisableEndpoint(ctx context.Context, d *models.WebhookDelivery, challenge, reason string, firstFailure *time.Time) (bool, error) {
	cmd, err := r.db.Exec(ctx, `
		UPDATE webhook_endpoints
		SET enabled = false, auto_disabled_at = NOW(), disabled_reason = @reason, updated_at = NOW(),
		    verification_token = CASE WHEN oauth_grant_id IS NULL THEN verification_token ELSE '' END
		WHERE `+claimedEndpoint+` AND (@challenge = '' OR verification_token = @challenge) AND (oauth_grant_id IS NULL OR enabled)
		  AND (@first::timestamptz IS NULL OR first_failure_at = @first)
	`, deliveryArgs(d, pgx.NamedArgs{"reason": reason, "challenge": challenge, "first": firstFailure}))
	return cmd.RowsAffected() > 0, err
}

func (r *webhookRepository) ListEndpointsForOrg(ctx context.Context, orgID uuid.UUID) ([]models.WebhookEndpoint, error) {
	rows, err := r.db.Query(ctx, `SELECT `+endpointCols+` FROM webhook_endpoints WHERE organization_id = $1 ORDER BY created_at DESC`, orgID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []models.WebhookEndpoint
	for rows.Next() {
		var e models.WebhookEndpoint
		if err := scanEndpoint(rows, &e); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

// UpsertAppEndpoint creates or updates the managed webhook endpoint for an
// (app, org) pair. It is created verified + enabled (the org authorized the app
// and the URL is inside the app's allowed domains), so it receives events
// immediately. event_types is the scope-filtered set the org's grant allows.
func (r *webhookRepository) UpsertAppEndpoint(ctx context.Context, orgID, appID uuid.UUID, url, secret string, eventTypes []string) error {
	sealed, serr := r.sealSecret(secret)
	if serr != nil {
		return serr
	}
	_, err := r.db.Exec(ctx, `
		INSERT INTO webhook_endpoints (
			id, organization_id, url, description, secret, event_types, enabled,
			oauth_application_id, verification_token, verified_at, ownership_confirmed,
			created_at, updated_at
		) VALUES (gen_random_uuid(), $1, $2, $3, $4, $5, true, $6, '', NOW(), true, NOW(), NOW())
		ON CONFLICT (oauth_application_id, organization_id) WHERE oauth_application_id IS NOT NULL
		DO UPDATE SET url = EXCLUDED.url, secret = EXCLUDED.secret,
		    event_types = EXCLUDED.event_types, enabled = true,
		    auto_disabled_at = NULL, disabled_reason = NULL, updated_at = NOW()
	`, orgID, url, "Managed by OAuth app", sealed, textArray(eventTypes), appID)
	return err
}

// DeleteAppEndpointsExcept removes managed endpoints for the app whose org is
// NOT in keepOrgIDs (i.e. orgs that revoked the app, or all of them when the app
// disables its webhook). An empty keep list deletes every endpoint for the app.
func (r *webhookRepository) DeleteAppEndpointsExcept(ctx context.Context, appID uuid.UUID, keepOrgIDs []uuid.UUID) error {
	if len(keepOrgIDs) == 0 {
		_, err := r.db.Exec(ctx, `DELETE FROM webhook_endpoints WHERE oauth_application_id = $1`, appID)
		return err
	}
	_, err := r.db.Exec(ctx,
		`DELETE FROM webhook_endpoints WHERE oauth_application_id = $1 AND NOT (organization_id = ANY($2))`,
		appID, keepOrgIDs)
	return err
}

func (r *webhookRepository) ListEndpointsByApp(ctx context.Context, appID uuid.UUID) ([]models.WebhookEndpoint, error) {
	rows, err := r.db.Query(ctx, `SELECT `+endpointCols+` FROM webhook_endpoints WHERE oauth_application_id = $1 ORDER BY created_at DESC`, appID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []models.WebhookEndpoint
	for rows.Next() {
		var e models.WebhookEndpoint
		if err := scanEndpoint(rows, &e); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

func (r *webhookRepository) ListDeliveriesByApp(ctx context.Context, appID uuid.UUID, filter models.WebhookDeliveryFilter) ([]models.WebhookDelivery, bool, error) {
	limit := filter.Limit
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	args := []any{appID}
	where := `endpoint_id IN (SELECT id FROM webhook_endpoints WHERE oauth_application_id = $1)`
	if filter.Status != "" {
		args = append(args, filter.Status)
		where += fmt.Sprintf(" AND status = $%d", len(args))
	}
	if filter.EventType != "" {
		args = append(args, filter.EventType)
		where += fmt.Sprintf(" AND event_type = $%d", len(args))
	}
	args = append(args, limit+1, filter.Offset)
	q := `SELECT ` + deliveryCols + ` FROM webhook_deliveries WHERE ` + where +
		fmt.Sprintf(" ORDER BY created_at DESC, id DESC LIMIT $%d OFFSET $%d", len(args)-1, len(args))
	rows, err := r.db.Query(ctx, q, args...)
	if err != nil {
		return nil, false, err
	}
	defer rows.Close()
	var out []models.WebhookDelivery
	for rows.Next() {
		var d models.WebhookDelivery
		if err := scanDelivery(rows, &d); err != nil {
			return nil, false, err
		}
		out = append(out, d)
	}
	if err := rows.Err(); err != nil {
		return nil, false, err
	}
	hasMore := len(out) > limit
	if hasMore {
		out = out[:limit]
	}
	return out, hasMore, nil
}

const matchingWebhookEndpointsSQL = `FROM webhook_endpoints
		WHERE organization_id = $1
		  AND enabled
		  AND verified_at IS NOT NULL
		  AND (event_types @> ARRAY[$2]::text[] OR (cardinality(event_types) = 0 AND NOT $3))`

func (r *webhookRepository) MatchingEndpoints(ctx context.Context, orgID uuid.UUID, eventType models.WebhookEventType) ([]models.WebhookEndpoint, error) {
	// Only enabled, verified endpoints receive events. Empty event_types matches
	// everything EXCEPT firehose events, which require an explicit subscription.
	isFirehose := models.IsFirehoseEvent(eventType)
	rows, err := r.db.Query(ctx, `
		SELECT `+endpointCols+`
		`+matchingWebhookEndpointsSQL, orgID, string(eventType), isFirehose)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []models.WebhookEndpoint
	for rows.Next() {
		var e models.WebhookEndpoint
		if err := scanEndpoint(rows, &e); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

// WebhookDeliveryChannel is the NOTIFY channel an enqueued delivery signals.
const WebhookDeliveryChannel = "warmbly_webhook_delivery"

// webhookNotifyEvery spaces this process's notifications, since commits that NOTIFY serialize on one lock; the woken poll then drains what follows.
const webhookNotifyEvery = 200 * time.Millisecond

var lastDeliveryNotify atomic.Int64

func deliveryNotifyDue() bool {
	now, last := time.Now().UnixNano(), lastDeliveryNotify.Load()
	return now-last >= int64(webhookNotifyEvery) && lastDeliveryNotify.CompareAndSwap(last, now)
}

func (r *webhookRepository) EnqueueDelivery(ctx context.Context, delivery *models.WebhookDelivery) error {
	if id := SendResultEffectEventID(ctx); id != uuid.Nil {
		delivery.ID = uuid.NewSHA1(id, []byte(delivery.EndpointID.String()))
	}
	if delivery.ID == uuid.Nil {
		delivery.ID = uuid.New()
	}
	if delivery.MaxAttempts == 0 {
		delivery.MaxAttempts = 8
	}
	if delivery.NextAttemptAt.IsZero() {
		delivery.NextAttemptAt = time.Now().UTC()
	}
	if delivery.Status == "" {
		delivery.Status = models.WebhookDeliveryPending
	}
	insert := `
		INSERT INTO webhook_deliveries (
			id, endpoint_id, organization_id, event_type, event_id, payload,
			status, attempt_count, max_attempts, next_attempt_at, created_at, updated_at
		) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, NOW(), NOW()) ON CONFLICT(id) DO NOTHING`
	if deliveryNotifyDue() {
		// Delivered on commit, so a listening delivery worker wakes once the row is visible.
		insert = `WITH queued AS (` + insert + `) SELECT pg_notify('` + WebhookDeliveryChannel + `', '')`
	}
	_, err := r.db.Exec(ctx, insert,
		delivery.ID, delivery.EndpointID, delivery.OrganizationID,
		delivery.EventType, delivery.EventID, json.RawMessage(delivery.Payload),
		string(delivery.Status), delivery.AttemptCount, delivery.MaxAttempts,
		delivery.NextAttemptAt,
	)
	return err
}

// The worker capability is internal. Both queues are pending in the delivery log.
const deliveryStatus = `CASE WHEN status = 'grant_pending' THEN 'pending' ELSE status END`

const deliveryCols = `id, endpoint_id, organization_id, event_type, event_id, payload,
	` + deliveryStatus + `, attempt_count, max_attempts, next_attempt_at, last_attempt_at,
	response_status, response_body_excerpt, error_reason, created_at, updated_at`

func scanDelivery(row pgx.Row, d *models.WebhookDelivery) error {
	var status string
	if err := row.Scan(
		&d.ID, &d.EndpointID, &d.OrganizationID, &d.EventType, &d.EventID,
		&d.Payload, &status, &d.AttemptCount, &d.MaxAttempts,
		&d.NextAttemptAt, &d.LastAttemptAt,
		&d.ResponseStatus, &d.ResponseBodyExcerpt, &d.ErrorReason,
		&d.CreatedAt, &d.UpdatedAt,
	); err != nil {
		return err
	}
	d.Status = models.WebhookDeliveryStatus(status)
	return nil
}

// ClaimDueDeliveries atomically picks up to `limit` deliveries due for
// dispatch, marks them in_flight, and returns them. The SKIP LOCKED clause
// lets multiple dispatcher workers run concurrently without colliding.
func (r *webhookRepository) ClaimDueDeliveries(ctx context.Context, limit int) ([]models.WebhookDelivery, error) {
	// Keep the grant lookup per endpoint so PostgreSQL can reuse it across a paused backlog.
	rows, err := r.db.Query(ctx, `
		WITH claimed AS (
			SELECT d.id FROM webhook_deliveries d
			LEFT JOIN LATERAL (
			    SELECT access.allowed, NOT enabled AND auto_disabled_at IS NOT NULL AS paused
			    FROM webhook_endpoints
			    CROSS JOIN LATERAL (`+connectionGrantAccess+`) access
			    WHERE d.status = 'grant_pending' AND id = d.endpoint_id AND organization_id = d.organization_id
			    LIMIT 1
			) callback ON true
			WHERE d.status IN ('pending', 'grant_pending')
			  AND d.next_attempt_at <= NOW()
			  AND (callback.allowed IS NULL OR (callback.allowed AND (NOT callback.paused OR d.event_type = @test)))
			ORDER BY d.next_attempt_at ASC
			FOR UPDATE OF d SKIP LOCKED
			LIMIT @limit
		)
		UPDATE webhook_deliveries d
		SET status = 'in_flight',
		    attempt_count = attempt_count + 1,
		    last_attempt_at = GREATEST(NOW(), d.last_attempt_at + INTERVAL '1 microsecond'),
		    updated_at = NOW()
		FROM claimed
		WHERE d.id = claimed.id
		RETURNING d.id, d.endpoint_id, d.organization_id, d.event_type, d.event_id,
		          d.payload, d.status, d.attempt_count, d.max_attempts,
		          d.next_attempt_at, d.last_attempt_at,
		          d.response_status, d.response_body_excerpt, d.error_reason,
		          d.created_at, d.updated_at
	`, connectionGrantArgs(pgx.NamedArgs{"test": models.WebhookEventEndpointTest, "limit": limit}))
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []models.WebhookDelivery
	for rows.Next() {
		var d models.WebhookDelivery
		if err := scanDelivery(rows, &d); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

func (r *webhookRepository) ReclaimStuckDeliveries(ctx context.Context, olderThan time.Duration) (int64, error) {
	cutoff := time.Now().UTC().Add(-olderThan)
	cmd, err := r.db.Exec(ctx, `
		UPDATE webhook_deliveries
		SET status = 'pending', next_attempt_at = NOW(), updated_at = NOW()
		WHERE status = 'in_flight' AND updated_at < $1
	`, cutoff)
	if err != nil {
		return 0, err
	}
	return cmd.RowsAffected(), nil
}

func (r *webhookRepository) MarkDelivered(ctx context.Context, d *models.WebhookDelivery, responseStatus int) error {
	_, err := r.db.Exec(ctx, `
		UPDATE webhook_deliveries
		SET status = 'delivered',
		    response_status = @status,
		    error_reason = NULL,
		    updated_at = NOW()
		WHERE `+currentDeliveryClaim, deliveryArgs(d, pgx.NamedArgs{"status": responseStatus}))
	return err
}

func (r *webhookRepository) MarkRetry(ctx context.Context, d *models.WebhookDelivery, nextAttemptAt time.Time, responseStatus *int, errorReason, bodyExcerpt string) error {
	_, err := r.db.Exec(ctx, `
		UPDATE webhook_deliveries
		SET status = 'pending',
		    next_attempt_at = @next,
		    response_status = @status,
		    response_body_excerpt = NULLIF(@body, ''),
		    error_reason = NULLIF(@reason, ''),
		    updated_at = NOW()
		WHERE `+currentDeliveryClaim, deliveryArgs(d, pgx.NamedArgs{
		"next": nextAttemptAt, "status": responseStatus, "body": bodyExcerpt, "reason": errorReason,
	}))
	return err
}

func (r *webhookRepository) MarkAbandoned(ctx context.Context, d *models.WebhookDelivery, errorReason string) error {
	_, err := r.db.Exec(ctx, `
		UPDATE webhook_deliveries
		SET status = 'abandoned',
		    error_reason = @reason,
		    updated_at = NOW()
		WHERE `+currentDeliveryClaim, deliveryArgs(d, pgx.NamedArgs{"reason": errorReason}))
	return err
}

// An unsent attempt returns to the queue without consuming a retry.
func (r *webhookRepository) DeferDelivery(ctx context.Context, d *models.WebhookDelivery, nextAttemptAt time.Time) error {
	_, err := r.db.Exec(ctx, `
		UPDATE webhook_deliveries
		SET status = 'pending',
		    attempt_count = GREATEST(attempt_count - 1, 0),
		    next_attempt_at = @next,
		    updated_at = NOW()
		WHERE `+currentDeliveryClaim, deliveryArgs(d, pgx.NamedArgs{"next": nextAttemptAt}))
	return err
}

func (r *webhookRepository) GetDelivery(ctx context.Context, orgID, deliveryID uuid.UUID) (*models.WebhookDelivery, error) {
	d := &models.WebhookDelivery{}
	err := scanDelivery(
		r.db.QueryRow(ctx, `SELECT `+deliveryCols+` FROM webhook_deliveries WHERE id = $1 AND organization_id = $2`, deliveryID, orgID),
		d,
	)
	if errors.Is(err, pgx.ErrNoRows) || errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return d, nil
}

func (r *webhookRepository) RedeliverDelivery(ctx context.Context, orgID, deliveryID uuid.UUID) error {
	cmd, err := r.db.Exec(ctx, `
		UPDATE webhook_deliveries d
		SET status = 'pending',
		    attempt_count = 0,
		    next_attempt_at = NOW(),
		    error_reason = NULL,
		    response_status = NULL,
		    response_body_excerpt = NULL,
		    updated_at = NOW()
		WHERE d.id = $1 AND d.organization_id = $2
		  AND (d.event_type <> $3 OR NOT EXISTS (
		      SELECT 1 FROM webhook_endpoints e WHERE e.id = d.endpoint_id
		        AND e.organization_id = d.organization_id AND e.oauth_grant_id IS NOT NULL
		  ))
	`, deliveryID, orgID, models.WebhookEventEndpointTest)
	if err != nil {
		return err
	}
	if cmd.RowsAffected() == 0 {
		return ErrWebhookDeliveryNotFound
	}
	return nil
}

func (r *webhookRepository) ListDeliveries(ctx context.Context, orgID uuid.UUID, filter models.WebhookDeliveryFilter) ([]models.WebhookDelivery, bool, error) {
	limit := filter.Limit
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	// Build the WHERE incrementally so optional filters stay index-friendly.
	args := []any{orgID}
	where := `organization_id = $1`
	if filter.EndpointID != nil {
		args = append(args, *filter.EndpointID)
		where += fmt.Sprintf(" AND endpoint_id = $%d", len(args))
	}
	if filter.Status != "" {
		args = append(args, filter.Status)
		where += fmt.Sprintf(" AND "+deliveryStatus+" = $%d", len(args))
	}
	if filter.EventType != "" {
		args = append(args, filter.EventType)
		where += fmt.Sprintf(" AND event_type = $%d", len(args))
	}
	// Fetch one extra row to compute has_more without a count query.
	args = append(args, limit+1, filter.Offset)
	q := `SELECT ` + deliveryCols + ` FROM webhook_deliveries WHERE ` + where +
		fmt.Sprintf(" ORDER BY created_at DESC, id DESC LIMIT $%d OFFSET $%d", len(args)-1, len(args))

	rows, err := r.db.Query(ctx, q, args...)
	if err != nil {
		return nil, false, err
	}
	defer rows.Close()

	var out []models.WebhookDelivery
	for rows.Next() {
		var d models.WebhookDelivery
		if err := scanDelivery(rows, &d); err != nil {
			return nil, false, err
		}
		out = append(out, d)
	}
	if err := rows.Err(); err != nil {
		return nil, false, err
	}
	hasMore := len(out) > limit
	if hasMore {
		out = out[:limit]
	}
	return out, hasMore, nil
}

func (r *webhookRepository) UpdateEndpointHealthOnSuccess(ctx context.Context, d *models.WebhookDelivery, challenge string) error {
	_, err := r.db.Exec(ctx, `
		UPDATE webhook_endpoints
		SET last_success_at = NOW(),
		    consecutive_failures = 0,
		    first_failure_at = NULL,
		    last_failure_reason = NULL,
		    updated_at = NOW()
		WHERE `+claimedEndpoint+` AND (@challenge = '' OR verification_token = @challenge) AND (oauth_grant_id IS NULL OR enabled)
	`, deliveryArgs(d, pgx.NamedArgs{"challenge": challenge}))
	return err
}

func (r *webhookRepository) UpdateEndpointHealthOnFailure(ctx context.Context, d *models.WebhookDelivery, challenge, reason string) (int, *time.Time, error) {
	var consecutive int
	var firstFailure *time.Time
	err := r.db.QueryRow(ctx, `
		UPDATE webhook_endpoints
		SET last_failure_at = NOW(),
		    last_failure_reason = @reason,
		    consecutive_failures = consecutive_failures + 1,
		    first_failure_at = COALESCE(first_failure_at, NOW()),
		    updated_at = NOW()
		WHERE `+claimedEndpoint+` AND (@challenge = '' OR verification_token = @challenge)
		RETURNING consecutive_failures, first_failure_at
	`, deliveryArgs(d, pgx.NamedArgs{"reason": reason, "challenge": challenge})).Scan(&consecutive, &firstFailure)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, nil, ErrWebhookEndpointNotFound
	}
	if err != nil {
		return 0, nil, err
	}
	return consecutive, firstFailure, nil
}

func (r *webhookRepository) RecordEventDrop(ctx context.Context, orgID uuid.UUID, eventType models.WebhookEventType) error {
	_, err := r.db.Exec(ctx, `
		INSERT INTO webhook_event_drops (organization_id, event_type, day, dropped_windows, last_dropped_at)
		VALUES ($1, $2, CURRENT_DATE, 1, NOW())
		ON CONFLICT (organization_id, event_type, day)
		DO UPDATE SET dropped_windows = webhook_event_drops.dropped_windows + 1, last_dropped_at = NOW()
	`, orgID, string(eventType))
	return err
}

func (r *webhookRepository) ListEventDrops(ctx context.Context, orgID uuid.UUID, since time.Time) ([]models.WebhookEventDrop, error) {
	rows, err := r.db.Query(ctx, `
		SELECT event_type, day, dropped_windows, last_dropped_at
		FROM webhook_event_drops
		WHERE organization_id = $1 AND day >= $2
		ORDER BY day DESC, dropped_windows DESC
	`, orgID, since)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []models.WebhookEventDrop{}
	for rows.Next() {
		var d models.WebhookEventDrop
		if err := rows.Scan(&d.EventType, &d.Day, &d.DroppedWindows, &d.LastDroppedAt); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

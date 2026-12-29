package repository

import (
	"context"
	"errors"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/warmbly/warmbly/internal/infrastructure/db"
	"github.com/warmbly/warmbly/internal/models"
)

// DomainGrantRepository stores administrator grants over whole domains. Every
// read a caller can reach is scoped by organization.
type DomainGrantRepository interface {
	// Upsert records a verified grant, updating a previous one for the same tenant. An administrator's proof adds to its
	// domains; without one, a grant that had stopped working no longer covers the tenant's later domains.
	Upsert(ctx context.Context, g *models.DomainGrant, createdBy uuid.UUID) error
	// Reapprove records an administrator's new proof on the grant g.ID names. It reports false, and creates nothing, when
	// that grant is gone.
	Reapprove(ctx context.Context, g *models.DomainGrant) (bool, error)
	List(ctx context.Context, orgID uuid.UUID) ([]models.DomainGrant, error)
	Get(ctx context.Context, orgID, id uuid.UUID) (*models.DomainGrant, error)
	// GetByID skips the organization; the caller checks it against the mailbox.
	GetByID(ctx context.Context, id uuid.UUID) (*models.DomainGrant, error)
	SetStatus(ctx context.Context, id uuid.UUID, status, lastError string) error
	// AddDomains widens an active grant that covers its whole tenant. It reports false, and changes nothing, for any other
	// grant and for one deleted meanwhile.
	AddDomains(ctx context.Context, id uuid.UUID, domains []string) (bool, error)
	// SettleCoverage marks grants an older release recorded from an administrator's proof as covering their tenant.
	SettleCoverage(ctx context.Context) error
	// Delete removes the grant and returns the mailboxes it connected.
	Delete(ctx context.Context, orgID, id uuid.UUID) ([]uuid.UUID, error)
	// ForDomain is the workspace's active grant covering a domain for a provider, nil when none.
	ForDomain(ctx context.Context, orgID uuid.UUID, provider, domain string) (*models.DomainGrant, error)
	ListActive(ctx context.Context) ([]models.DomainGrant, error)
	// InactiveMailboxes are the grant's mailboxes a failure took out of work, never one switched off by hand.
	InactiveMailboxes(ctx context.Context, id uuid.UUID) ([]uuid.UUID, error)
	// AwaitsGoogleGrant reports Google mailboxes on the domain that sign in through a grant the workspace no longer holds, as after an import.
	AwaitsGoogleGrant(ctx context.Context, orgID uuid.UUID, domain string) (bool, error)
}

type domainGrantRepository struct{ DB *db.DB }

func NewDomainGrantRepository(database *db.DB) DomainGrantRepository {
	return &domainGrantRepository{DB: database}
}

const grantColumns = `g.id, g.organization_id, g.provider, g.tenant, g.admin_email, g.domains, g.status, g.last_error,
	g.verified_at, g.created_at,
	(SELECT count(*) FROM email_accounts ea WHERE ea.domain_grant_id = g.id), g.purchased, COALESCE(g.covers_tenant, false)`

func scanGrant(row pgx.Row, g *models.DomainGrant) error {
	return row.Scan(&g.ID, &g.OrganizationID, &g.Provider, &g.Tenant, &g.AdminEmail, &g.Domains, &g.Status, &g.LastError,
		&g.VerifiedAt, &g.CreatedAt, &g.Mailboxes, &g.Purchased, &g.CoversTenant)
}

func (r *domainGrantRepository) Upsert(ctx context.Context, g *models.DomainGrant, createdBy uuid.UUID) error {
	lowered := make([]string, 0, len(g.Domains))
	for _, d := range g.Domains {
		lowered = append(lowered, strings.ToLower(strings.TrimSpace(d)))
	}
	query := `
		INSERT INTO mailbox_domain_grants (id, organization_id, provider, tenant, admin_email, domains, status, last_error, verified_at, created_by, purchased, covers_tenant)
		VALUES ($1, $2, $3, $4, $5, $6, 'active', '', now(), $7, $8, $9)
		ON CONFLICT (organization_id, provider, tenant) DO UPDATE
		SET admin_email = EXCLUDED.admin_email,
		    domains = CASE WHEN EXCLUDED.covers_tenant
		        THEN ARRAY(SELECT DISTINCT d FROM unnest(mailbox_domain_grants.domains || EXCLUDED.domains) AS d ORDER BY d)
		        ELSE EXCLUDED.domains END,
		    status = 'active', last_error = '',
		    verified_at = now(), updated_at = now(), purchased = EXCLUDED.purchased,
		    covers_tenant = CASE WHEN EXCLUDED.covers_tenant THEN true
		        WHEN mailbox_domain_grants.status <> 'active' THEN false
		        ELSE mailbox_domain_grants.covers_tenant END
		RETURNING id`
	if err := r.DB.QueryRow(ctx, query, g.ID, g.OrganizationID, g.Provider, g.Tenant, g.AdminEmail, lowered, createdBy, g.Purchased, g.CoversTenant).Scan(&g.ID); err != nil {
		db.CaptureError(err, query, nil, "queryrow")
		return err
	}
	return nil
}

func (r *domainGrantRepository) Reapprove(ctx context.Context, g *models.DomainGrant) (bool, error) {
	query := `UPDATE mailbox_domain_grants
		SET domains = ARRAY(SELECT DISTINCT d FROM unnest(domains || $5::text[]) AS d ORDER BY d),
		    status = 'active', last_error = '', verified_at = now(), updated_at = now(), covers_tenant = true
		WHERE id = $1 AND organization_id = $2 AND provider = $3 AND lower(tenant) = lower($4)`
	tag, err := r.DB.Exec(ctx, query, g.ID, g.OrganizationID, g.Provider, g.Tenant, g.Domains)
	if err != nil {
		db.CaptureError(err, query, nil, "exec")
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

func (r *domainGrantRepository) List(ctx context.Context, orgID uuid.UUID) ([]models.DomainGrant, error) {
	query := `SELECT ` + grantColumns + ` FROM mailbox_domain_grants g WHERE g.organization_id = $1 ORDER BY g.created_at`
	rows, err := r.DB.Query(ctx, query, orgID)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	out := make([]models.DomainGrant, 0)
	for rows.Next() {
		var g models.DomainGrant
		if err := scanGrant(rows, &g); err != nil {
			db.CaptureError(err, query, nil, "scan")
			return nil, err
		}
		out = append(out, g)
	}
	return out, rows.Err()
}

func (r *domainGrantRepository) one(ctx context.Context, query string, args ...any) (*models.DomainGrant, error) {
	var g models.DomainGrant
	if err := scanGrant(r.DB.QueryRow(ctx, query, args...), &g); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil
		}
		db.CaptureError(err, query, nil, "queryrow")
		return nil, err
	}
	return &g, nil
}

func (r *domainGrantRepository) Get(ctx context.Context, orgID, id uuid.UUID) (*models.DomainGrant, error) {
	return r.one(ctx, `SELECT `+grantColumns+` FROM mailbox_domain_grants g WHERE g.organization_id = $1 AND g.id = $2`, orgID, id)
}

func (r *domainGrantRepository) GetByID(ctx context.Context, id uuid.UUID) (*models.DomainGrant, error) {
	return r.one(ctx, `SELECT `+grantColumns+` FROM mailbox_domain_grants g WHERE g.id = $1`, id)
}

func (r *domainGrantRepository) ForDomain(ctx context.Context, orgID uuid.UUID, provider, domain string) (*models.DomainGrant, error) {
	return r.one(ctx, `SELECT `+grantColumns+` FROM mailbox_domain_grants g
		WHERE g.organization_id = $1 AND g.provider = $2 AND g.status = 'active' AND lower($3) = ANY(g.domains)
		ORDER BY g.verified_at DESC NULLS LAST LIMIT 1`, orgID, provider, domain)
}

func (r *domainGrantRepository) SetStatus(ctx context.Context, id uuid.UUID, status, lastError string) error {
	query := `UPDATE mailbox_domain_grants SET status = $2, last_error = $3, updated_at = now(),
		verified_at = CASE WHEN $2 = 'active' THEN now() ELSE verified_at END WHERE id = $1`
	if _, err := r.DB.Exec(ctx, query, id, status, lastError); err != nil {
		db.CaptureError(err, query, nil, "exec")
		return err
	}
	return nil
}

func (r *domainGrantRepository) AddDomains(ctx context.Context, id uuid.UUID, domains []string) (bool, error) {
	query := `UPDATE mailbox_domain_grants
		SET domains = ARRAY(SELECT DISTINCT d FROM unnest(domains || $2::text[]) AS d ORDER BY d), updated_at = now()
		WHERE id = $1 AND covers_tenant AND status = 'active'`
	tag, err := r.DB.Exec(ctx, query, id, domains)
	if err != nil {
		db.CaptureError(err, query, nil, "exec")
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

func (r *domainGrantRepository) SettleCoverage(ctx context.Context) error {
	query := `UPDATE mailbox_domain_grants g SET covers_tenant = true
		WHERE g.covers_tenant IS NULL AND EXISTS (
			SELECT 1 FROM audit_logs a WHERE a.organization_id = g.organization_id
				AND a.entity_type = 'mailbox_grant' AND a.entity_id = g.id AND a.action = 'create')`
	if _, err := r.DB.Exec(ctx, query); err != nil {
		db.CaptureError(err, query, nil, "exec")
		return err
	}
	return nil
}

func (r *domainGrantRepository) Delete(ctx context.Context, orgID, id uuid.UUID) ([]uuid.UUID, error) {
	var ids []uuid.UUID
	query := `SELECT ea.id FROM email_accounts ea JOIN mailbox_domain_grants g ON g.id = ea.domain_grant_id
		WHERE g.organization_id = $1 AND g.id = $2`
	rows, err := r.DB.Query(ctx, query, orgID, id)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	for rows.Next() {
		var a uuid.UUID
		if err := rows.Scan(&a); err != nil {
			rows.Close()
			return nil, err
		}
		ids = append(ids, a)
	}
	rows.Close()
	if _, err := r.DB.Exec(ctx, `DELETE FROM mailbox_domain_grants WHERE organization_id = $1 AND id = $2`, orgID, id); err != nil {
		db.CaptureError(err, "delete mailbox_domain_grants", nil, "exec")
		return nil, err
	}
	return ids, nil
}

func (r *domainGrantRepository) ListActive(ctx context.Context) ([]models.DomainGrant, error) {
	query := `SELECT ` + grantColumns + ` FROM mailbox_domain_grants g ORDER BY g.updated_at LIMIT 500`
	rows, err := r.DB.Query(ctx, query)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	var out []models.DomainGrant
	for rows.Next() {
		var g models.DomainGrant
		if err := scanGrant(rows, &g); err != nil {
			return nil, err
		}
		out = append(out, g)
	}
	return out, rows.Err()
}

func (r *domainGrantRepository) InactiveMailboxes(ctx context.Context, id uuid.UUID) ([]uuid.UUID, error) {
	// Only mailboxes a failure stopped: revoked (a workspace import, a provider
	// revocation) or inactive with an unresolved error. One switched off by hand has no error.
	query := `SELECT id FROM email_accounts ea WHERE ea.domain_grant_id = $1
		AND (ea.status = 'revoked' OR (ea.status = 'inactive' AND EXISTS (
			SELECT 1 FROM email_account_errors e WHERE e.email_account_id = ea.id AND e.resolved_at IS NULL)))`
	rows, err := r.DB.Query(ctx, query, id)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	var out []uuid.UUID
	for rows.Next() {
		var a uuid.UUID
		if err := rows.Scan(&a); err != nil {
			return nil, err
		}
		out = append(out, a)
	}
	return out, rows.Err()
}

// VendorReconnect is a vendor-linked mailbox whose password stopped working.
type VendorReconnect struct {
	AccountID       uuid.UUID
	OrgID           uuid.UUID
	ConnectionID    uuid.UUID
	VendorMailboxID string
	Email           string
}

// VendorConnectionRepository stores inbox vendor accounts. Every read a
// caller can reach is scoped by organization.
type VendorConnectionRepository interface {
	Create(ctx context.Context, c *models.VendorConnection, createdBy uuid.UUID) error
	SaveGraphKitLink(ctx context.Context, orgID, userID, accountID uuid.UUID, pair *GraphKitWorkspace, label string, autoAdd bool) (uuid.UUID, error)
	PendingGraphKitImports(ctx context.Context, orgID uuid.UUID) (map[string]uuid.UUID, error)
	GraphKitAutoAddExclusions(ctx context.Context, orgID, connectionID uuid.UUID) (map[string]bool, error)
	List(ctx context.Context, orgID uuid.UUID) ([]models.VendorConnection, error)
	// Get returns the connection with its sealed credentials.
	Get(ctx context.Context, orgID, id uuid.UUID) (*models.VendorConnection, error)
	Delete(ctx context.Context, c *models.VendorConnection) (bool, error)
	// Update replaces the label and, when sealed is not empty, the credentials.
	Update(ctx context.Context, orgID, id uuid.UUID, label, sealed string) (bool, error)
	// SetAutoAdd turns importing a connection's new mailboxes as they appear on or off.
	SetAutoAdd(ctx context.Context, orgID, id uuid.UUID, on bool) (bool, error)
	// AutoAddConnections are connections of vendor that import new mailboxes on their own, across organizations.
	AutoAddConnections(ctx context.Context, vendor string, limit int) ([]models.VendorConnection, error)
	SetStatus(ctx context.Context, c *models.VendorConnection, status, lastError string) (bool, error)
	// ReconnectCandidates are vendor-linked SMTP/IMAP mailboxes out of work on a credential error.
	ReconnectCandidates(ctx context.Context, limit int) ([]VendorReconnect, error)
	// LinkedGoogleMailboxes are the organization's Google mailboxes linked to one vendor connection.
	LinkedGoogleMailboxes(ctx context.Context, orgID, connectionID uuid.UUID) ([]VendorReconnect, error)
	AutoSwitchCandidates(ctx context.Context, vendors []string, limit int) ([]SigninSwitchCandidate, error)
	StartSigninSwitch(ctx context.Context, orgID uuid.UUID, ids []uuid.UUID, automatic bool) ([]uuid.UUID, error)
	SetSigninSwitch(ctx context.Context, orgID, accountID uuid.UUID, status, message string) error
	SigninState(ctx context.Context, orgID, accountID uuid.UUID) (*models.MailboxSigninState, error)
}

type vendorConnectionRepository struct{ DB *db.DB }

func NewVendorConnectionRepository(database *db.DB) VendorConnectionRepository {
	return &vendorConnectionRepository{DB: database}
}

const vendorColumns = `c.id, c.organization_id, mailbox_vendor_name(c.vendor), c.vendor='graphkit_account', c.label, c.status, c.last_error, c.last_used_at, c.created_at, c.updated_at,
	(SELECT count(*) FROM email_accounts ea WHERE ea.vendor_connection_id = c.id), c.credentials, c.agency_connection_id, COALESCE(c.graphkit_auto_add, c.auto_add), c.created_by`

func scanVendor(row pgx.Row, c *models.VendorConnection) error {
	return row.Scan(&c.ID, &c.OrganizationID, &c.Vendor, &c.GraphKitAccount, &c.Label, &c.Status, &c.LastError, &c.LastUsedAt, &c.CreatedAt, &c.UpdatedAt,
		&c.Mailboxes, &c.Credentials, &c.AgencyConnectionID, &c.AutoAdd, &c.CreatedBy)
}

func (r *vendorConnectionRepository) Create(ctx context.Context, c *models.VendorConnection, createdBy uuid.UUID) error {
	query := `
		INSERT INTO mailbox_vendor_connections (id, organization_id, vendor, label, credentials, status, created_by, last_used_at, auto_add)
		VALUES ($1, $2, $3, $4, $5, 'active', $6, now(), $7)
		RETURNING created_at`
	if err := r.DB.QueryRow(ctx, query, c.ID, c.OrganizationID, c.Vendor, c.Label, c.Credentials, createdBy, c.AutoAdd).Scan(&c.CreatedAt); err != nil {
		db.CaptureError(err, query, nil, "queryrow")
		return err
	}
	c.Status = "active"
	return nil
}

// SaveGraphKitLink serializes first links and preserves the workspace's auto-add choice on retries.
func (r *vendorConnectionRepository) SaveGraphKitLink(ctx context.Context, orgID, userID, accountID uuid.UUID, pair *GraphKitWorkspace, label string, autoAdd bool) (uuid.UUID, error) {
	tx, err := r.DB.Begin(ctx)
	if err != nil {
		return uuid.Nil, err
	}
	defer tx.Rollback(ctx)
	if _, err := tx.Exec(ctx, `SELECT 1 FROM organizations WHERE id = $1 FOR NO KEY UPDATE`, orgID); err != nil {
		return uuid.Nil, err
	}
	if accountID != uuid.Nil {
		if pair != nil {
			return uuid.Nil, ErrGraphKitWorkspaceConflict
		}
		tag, err := tx.Exec(ctx, `INSERT INTO mailbox_vendor_connections AS c
			(id, organization_id, vendor, label, credentials, status, created_by, last_used_at, auto_add)
			VALUES ($1,$2,'graphkit_account',$3,'','active',$4,now(),$5)
			ON CONFLICT (id) DO UPDATE SET label=excluded.label, status='active', last_error='', last_used_at=now(),
			  created_by=CASE WHEN c.status='invalid' OR c.created_by IS NULL THEN excluded.created_by ELSE c.created_by END,
			  updated_at=now()
			WHERE c.organization_id=excluded.organization_id AND c.vendor='graphkit_account'`, accountID, orgID, label, userID, autoAdd)
		if err != nil {
			return uuid.Nil, err
		}
		if tag.RowsAffected() != 1 {
			return uuid.Nil, ErrGraphKitWorkspaceConflict
		}
		return accountID, tx.Commit(ctx)
	}
	if pair != nil {
		// A paired retry can restore its own vendor, never replace a separate active link.
		tag, err := tx.Exec(ctx, `UPDATE graphkit_workspace_connections c SET mailboxes_enabled=true,updated_at=now()
			FROM oauth_access_grants g WHERE c.organization_id=$1 AND c.grant_id=$2 AND c.kind='workspace' AND c.connection_id=$4 AND c.updated_at=$5
			AND g.id=c.grant_id AND g.organization_id=c.organization_id AND g.application_id=$3 AND `+grantIsLiveAs+`
			AND (c.mailboxes_enabled OR NOT EXISTS (SELECT 1 FROM mailbox_vendor_connections
				WHERE organization_id=$1 AND vendor='graphkit' AND status='active'))`, orgID, pair.GrantID, models.GraphKitWorkspaceApplicationID, pair.ConnectionID, pair.UpdatedAt)
		if err != nil {
			return uuid.Nil, err
		}
		if tag.RowsAffected() == 0 {
			return uuid.Nil, ErrGraphKitWorkspaceConflict
		}
	} else {
		var bound bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM graphkit_workspace_connections
			WHERE organization_id=$1 AND mailboxes_enabled)`, orgID).Scan(&bound); err != nil {
			return uuid.Nil, err
		}
		if bound {
			return uuid.Nil, ErrGraphKitWorkspaceConflict
		}
	}
	id, err := saveGraphKitLink(ctx, tx, orgID, userID, label, autoAdd)
	if err != nil {
		return uuid.Nil, err
	}
	return id, tx.Commit(ctx)
}

func saveGraphKitLink(ctx context.Context, tx pgx.Tx, orgID, userID uuid.UUID, label string, autoAdd bool) (uuid.UUID, error) {
	var id uuid.UUID
	err := tx.QueryRow(ctx, `UPDATE mailbox_vendor_connections
		SET label = $2, status = 'active', last_error = '', last_used_at = now(), updated_at = now(),
		    created_by = CASE WHEN status='invalid' OR created_by IS NULL THEN $3 ELSE created_by END
		WHERE organization_id = $1 AND vendor = 'graphkit' AND id = (
			SELECT id FROM mailbox_vendor_connections WHERE organization_id = $1 AND vendor = 'graphkit'
			ORDER BY (status='active') DESC, created_at, id LIMIT 1)
		RETURNING id`, orgID, label, userID).Scan(&id)
	if errors.Is(err, pgx.ErrNoRows) {
		id = uuid.New()
		_, err = tx.Exec(ctx, `INSERT INTO mailbox_vendor_connections
			(id, organization_id, vendor, label, credentials, status, created_by, last_used_at, auto_add)
			VALUES ($1, $2, 'graphkit', $3, '', 'active', $4, now(), $5)`, id, orgID, label, userID, autoAdd)
	}
	if err != nil {
		return uuid.Nil, err
	}
	return id, nil
}

func (r *vendorConnectionRepository) PendingGraphKitImports(ctx context.Context, orgID uuid.UUID) (map[string]uuid.UUID, error) {
	return pendingGraphKitImports(ctx, r.DB, orgID)
}

func (r *vendorConnectionRepository) GraphKitAutoAddExclusions(ctx context.Context, orgID, connectionID uuid.UUID) (map[string]bool, error) {
	rows, err := r.DB.Query(ctx, `SELECT x.vendor_mailbox_id FROM graphkit_auto_add_exclusions x
		JOIN mailbox_vendor_connections c ON c.id = x.connection_id
		WHERE c.organization_id = $1 AND c.id = $2 AND mailbox_vendor_name(c.vendor) = 'graphkit'`, orgID, connectionID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	skip := map[string]bool{}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		skip[id] = true
	}
	return skip, rows.Err()
}

func (r *vendorConnectionRepository) List(ctx context.Context, orgID uuid.UUID) ([]models.VendorConnection, error) {
	query := `SELECT ` + vendorColumns + ` FROM mailbox_vendor_connections c WHERE c.organization_id = $1 ORDER BY c.created_at`
	rows, err := r.DB.Query(ctx, query, orgID)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	out := make([]models.VendorConnection, 0)
	for rows.Next() {
		var c models.VendorConnection
		if err := scanVendor(rows, &c); err != nil {
			db.CaptureError(err, query, nil, "scan")
			return nil, err
		}
		c.Credentials = ""
		out = append(out, c)
	}
	return out, rows.Err()
}

func (r *vendorConnectionRepository) Get(ctx context.Context, orgID, id uuid.UUID) (*models.VendorConnection, error) {
	query := `SELECT ` + vendorColumns + ` FROM mailbox_vendor_connections c WHERE c.organization_id = $1 AND c.id = $2`
	var c models.VendorConnection
	if err := scanVendor(r.DB.QueryRow(ctx, query, orgID, id), &c); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil, nil
		}
		db.CaptureError(err, query, nil, "queryrow")
		return nil, err
	}
	return &c, nil
}

func (r *vendorConnectionRepository) Delete(ctx context.Context, c *models.VendorConnection) (bool, error) {
	// A new consent can complete while the previous grant is being revoked.
	tag, err := r.DB.Exec(ctx, `DELETE FROM mailbox_vendor_connections WHERE organization_id = $1 AND id = $2
		AND (vendor <> 'graphkit_account' OR updated_at = $3)`, c.OrganizationID, c.ID, c.UpdatedAt)
	if err != nil {
		db.CaptureError(err, "delete mailbox_vendor_connections", nil, "exec")
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

func (r *vendorConnectionRepository) Update(ctx context.Context, orgID, id uuid.UUID, label, sealed string) (bool, error) {
	query := `UPDATE mailbox_vendor_connections
		SET label = $3, credentials = CASE WHEN $4 = '' THEN credentials ELSE $4 END,
		    status = CASE WHEN $4 = '' THEN status ELSE 'active' END,
		    last_error = CASE WHEN $4 = '' THEN last_error ELSE '' END, updated_at = now()
		WHERE organization_id = $1 AND id = $2`
	tag, err := r.DB.Exec(ctx, query, orgID, id, label, sealed)
	if err != nil {
		db.CaptureError(err, query, nil, "exec")
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// A mailbox read can confirm its original active link. Only a link completion can restore one.
func (r *vendorConnectionRepository) SetStatus(ctx context.Context, c *models.VendorConnection, status, lastError string) (bool, error) {
	query := `UPDATE mailbox_vendor_connections SET status = $3, last_error = $4,
		updated_at = CASE WHEN mailbox_vendor_name(vendor)='graphkit' AND $3='active' THEN updated_at ELSE now() END,
		last_used_at = CASE WHEN $3 = 'active' THEN now() ELSE last_used_at END
		WHERE organization_id=$1 AND id=$2 AND (mailbox_vendor_name(vendor)<>'graphkit' OR (status='active' AND updated_at=$5))`
	tag, err := r.DB.Exec(ctx, query, c.OrganizationID, c.ID, status, lastError, c.UpdatedAt)
	if err != nil {
		db.CaptureError(err, query, nil, "exec")
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

func (r *vendorConnectionRepository) LinkedGoogleMailboxes(ctx context.Context, orgID, connectionID uuid.UUID) ([]VendorReconnect, error) {
	query := `
		SELECT ea.id, ea.organization_id, ea.vendor_connection_id, ea.vendor_mailbox_id, ea.email
		FROM email_accounts ea
		WHERE ea.organization_id = $1 AND ea.vendor_connection_id = $2 AND ea.vendor_mailbox_id <> ''
		  AND (ea.provider = 'gmail' OR (ea.provider = 'smtp_imap' AND ea.mail_host IN ('google_workspace', 'gmail')))
		ORDER BY lower(ea.email)`
	rows, err := r.DB.Query(ctx, query, orgID, connectionID)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	var out []VendorReconnect
	for rows.Next() {
		var v VendorReconnect
		if err := rows.Scan(&v.AccountID, &v.OrgID, &v.ConnectionID, &v.VendorMailboxID, &v.Email); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

func (r *vendorConnectionRepository) ReconnectCandidates(ctx context.Context, limit int) ([]VendorReconnect, error) {
	query := `
		SELECT ea.id, ea.organization_id, ea.vendor_connection_id, ea.vendor_mailbox_id, ea.email
		FROM email_accounts ea
		JOIN mailbox_vendor_connections c ON c.id = ea.vendor_connection_id AND c.status = 'active'
		WHERE ea.provider = 'smtp_imap' AND ea.status = 'inactive' AND ea.organization_id IS NOT NULL
		  AND EXISTS (SELECT 1 FROM email_account_errors e WHERE e.email_account_id = ea.id AND e.resolved_at IS NULL)
		-- Random, so mailboxes still cooling down cannot keep the rest from ever being tried.
		ORDER BY random()
		LIMIT $1`
	rows, err := r.DB.Query(ctx, query, limit)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	var out []VendorReconnect
	for rows.Next() {
		var v VendorReconnect
		if err := rows.Scan(&v.AccountID, &v.OrgID, &v.ConnectionID, &v.VendorMailboxID, &v.Email); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

func (r *domainGrantRepository) AwaitsGoogleGrant(ctx context.Context, orgID uuid.UUID, domain string) (bool, error) {
	query := `SELECT EXISTS (SELECT 1 FROM email_accounts
		WHERE organization_id = $1 AND provider = 'gmail' AND auth_method = 'delegated' AND domain_grant_id IS NULL
			AND lower(split_part(email, '@', 2)) = $2)`
	var ok bool
	if err := r.DB.QueryRow(ctx, query, orgID, strings.ToLower(domain)).Scan(&ok); err != nil {
		db.CaptureError(err, query, nil, "queryrow")
		return false, err
	}
	return ok, nil
}

func (r *vendorConnectionRepository) SetAutoAdd(ctx context.Context, orgID, id uuid.UUID, on bool) (bool, error) {
	query := `UPDATE mailbox_vendor_connections SET auto_add = $3, updated_at = now() WHERE organization_id = $1 AND id = $2`
	tag, err := r.DB.Exec(ctx, query, orgID, id, on)
	if err != nil {
		db.CaptureError(err, query, nil, "exec")
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

func (r *vendorConnectionRepository) AutoAddConnections(ctx context.Context, vendor string, limit int) ([]models.VendorConnection, error) {
	query := `SELECT ` + vendorColumns + ` FROM mailbox_vendor_connections c
		WHERE mailbox_vendor_name(c.vendor) = $1 AND COALESCE(c.graphkit_auto_add, c.auto_add) AND c.status = 'active' ORDER BY c.last_used_at NULLS FIRST LIMIT $2`
	rows, err := r.DB.Query(ctx, query, vendor, limit)
	if err != nil {
		db.CaptureError(err, query, nil, "query")
		return nil, err
	}
	defer rows.Close()
	out := make([]models.VendorConnection, 0)
	for rows.Next() {
		var c models.VendorConnection
		if err := scanVendor(rows, &c); err != nil {
			db.CaptureError(err, query, nil, "scan")
			return nil, err
		}
		c.Credentials = ""
		out = append(out, c)
	}
	return out, rows.Err()
}

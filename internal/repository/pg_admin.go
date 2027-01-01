package repository

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/utils/paging"
)

// AdminRepository defines the interface for admin data access
type AdminRepository interface {
	// GrantBootstrapAdmin grants admin permissions to the first owner of a
	// fresh install, where there is no existing admin to attribute the grant to.
	GrantBootstrapAdmin(ctx context.Context, userID uuid.UUID, permissions uint32) error

	// User Management
	SearchUsers(ctx context.Context, search *models.AdminUserSearch) (*models.AdminUsersResult, error)
	GetUserDetail(ctx context.Context, userID uuid.UUID) (*models.AdminUserDetail, error)
	GetUserPreview(ctx context.Context, userID uuid.UUID) (*models.AdminUserPreview, error)
	UpdateUserAdminPermissions(ctx context.Context, userID uuid.UUID, permissions uint32, grantedBy uuid.UUID) error
	// CountSuperAdmins reports how many users hold every live admin
	// permission, so the last one cannot be revoked through the API.
	CountSuperAdmins(ctx context.Context) (int, error)
	BanUser(ctx context.Context, userID, bannedBy uuid.UUID, reason string, scope uint32) error
	UnbanUser(ctx context.Context, userID, unbannedBy uuid.UUID, reason string) error
	GetUserBans(ctx context.Context, userID uuid.UUID) ([]models.UserBan, error)
	GetUserEmails(ctx context.Context, userID uuid.UUID, offset, limit int) ([]models.AdminWorkerEmail, *models.Pagination, error)
	ListAdmins(ctx context.Context, offset, limit int) (*models.AdminsResult, error)

	// Worker Management
	ListWorkers(ctx context.Context, offset, limit int) (*models.AdminWorkersResult, error)
	GetWorkerDetail(ctx context.Context, workerID uuid.UUID) (*models.AdminWorkerDetail, error)
	UpdateWorker(ctx context.Context, workerID uuid.UUID, update *models.AdminUpdateWorker) error
	GetWorkerEmails(ctx context.Context, workerID uuid.UUID, beforeAt time.Time, beforeID uuid.UUID, limit int) ([]models.AdminWorkerEmail, *models.Pagination, error)
	GetWorkerStats(ctx context.Context, workerID uuid.UUID) (*models.WorkerStats, error)
	ReassignEmails(ctx context.Context, emailIDs []uuid.UUID, newWorkerID uuid.UUID) error

	// Warmup Management
	ListWarmupPools(ctx context.Context) ([]models.WarmupPoolInfo, error)
	GetPoolParticipants(ctx context.Context, poolType string, offset, limit int) (*models.WarmupPoolParticipantsResult, error)
	ListBlockedAccounts(ctx context.Context, offset, limit int) (*models.AdminBlockedAccountsResult, error)
	BlockAccount(ctx context.Context, accountID uuid.UUID, blockedBy uuid.UUID, reason string) error
	UnblockAccount(ctx context.Context, accountID uuid.UUID) error

	// Warmup Appeals
	ListAppeals(ctx context.Context, status string, offset, limit int) (*models.WarmupAppealsResult, error)
	GetAppeal(ctx context.Context, appealID uuid.UUID) (*models.WarmupAppeal, error)
	ReviewAppeal(ctx context.Context, appealID uuid.UUID, reviewedBy uuid.UUID, approved bool, notes string) error

	// Campaign Management
	SearchCampaigns(ctx context.Context, search *models.AdminCampaignSearch) (*models.AdminCampaignsResult, error)
	GetCampaignDetail(ctx context.Context, campaignID uuid.UUID) (*models.AdminCampaignDetail, error)
	StopCampaign(ctx context.Context, campaignID uuid.UUID) (bool, error)

	// Audit Logs
	CreateAuditLog(ctx context.Context, log *models.AdminAuditLog) error
	SearchAuditLogs(ctx context.Context, search *models.AdminAuditLogSearch) (*models.AdminAuditLogsResult, error)

	// Analytics
	GetPlatformOverview(ctx context.Context) (*models.PlatformOverview, error)
	GetDailyEmailStats(ctx context.Context, startDate, endDate time.Time) ([]models.DailyEmailStats, error)
	GetHourlyEmailStats(ctx context.Context, date time.Time) ([]models.HourlyEmailStats, error)
	GetUserGrowthStats(ctx context.Context, startDate, endDate time.Time) ([]models.UserGrowthStats, error)
	GetAnalyticsTrends(ctx context.Context, days int) (*models.AnalyticsTrends, error)

	// User Rate Limits
	GetUserRateLimits(ctx context.Context, userID uuid.UUID) (*models.AdminUserRateLimits, error)
	UpdateUserRateLimits(ctx context.Context, userID, adminID uuid.UUID, update *models.UpdateUserRateLimitsRequest) error

	// Mailboxes (platform-wide). Joins email_accounts → users → orgs
	// so the admin table can answer "whose mailbox is this and where
	// does it live" without N+1 fetches.
	SearchMailboxesForAdmin(ctx context.Context, search *models.AdminMailboxSearch) (*models.AdminMailboxesResult, error)
	MailboxesOnDomains(ctx context.Context, domains []string, skip []uuid.UUID, limit int) ([]models.AdminMailboxTarget, int, error)
}

type adminRepository struct {
	db *pgxpool.Pool
}

// NewAdminRepository creates a new admin repository
func NewAdminRepository(db *pgxpool.Pool) AdminRepository {
	return &adminRepository{db: db}
}

// SearchUsers searches for users with pagination
func (r *adminRepository) SearchUsers(ctx context.Context, search *models.AdminUserSearch) (*models.AdminUsersResult, error) {
	limit := search.Limit
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{}
	argNum := 1

	whereClause := "WHERE 1=1"
	if search.Query != "" {
		whereClause += ` AND (u.email ILIKE $` + itoa(argNum) + ` OR u.first_name ILIKE $` + itoa(argNum) + ` OR u.last_name ILIKE $` + itoa(argNum) + `)`
		args = append(args, "%"+search.Query+"%")
		argNum++
	}

	if search.Status == "banned" {
		whereClause += ` AND u.banned_at IS NOT NULL`
	} else if search.Status == "active" {
		whereClause += ` AND u.banned_at IS NULL`
	}

	if search.IsAdmin != nil && *search.IsAdmin {
		whereClause += ` AND u.admin_permissions > 0`
	}

	if search.HasOverrides {
		whereClause += ` AND EXISTS (SELECT 1 FROM user_rate_limits url WHERE url.user_id = u.id)`
	}

	if search.FreeTrialUsed {
		whereClause += ` AND u.free_trial_used = TRUE`
	}

	if search.CreatedWithin > 0 {
		whereClause += ` AND u.created_at >= NOW() - ($` + itoa(argNum) + `::int * INTERVAL '1 day')`
		args = append(args, search.CreatedWithin)
		argNum++
	}

	// Local helpers keep the many optional clauses in the established
	// whereClause/argNum/itoa style. `frag` carries a single %d placeholder
	// for the bind position; date "before" bounds are made inclusive of the
	// whole day by comparing against the next midnight.
	addInt := func(frag string, v *int) {
		if v != nil {
			whereClause += " AND " + fmt.Sprintf(frag, argNum)
			args = append(args, *v)
			argNum++
		}
	}
	addAfter := func(col string, v *time.Time) {
		if v != nil {
			whereClause += " AND " + col + " >= $" + itoa(argNum)
			args = append(args, *v)
			argNum++
		}
	}
	addBefore := func(col string, v *time.Time) {
		if v != nil {
			whereClause += " AND " + col + " < ($" + itoa(argNum) + "::timestamptz + INTERVAL '1 day')"
			args = append(args, *v)
			argNum++
		}
	}

	// Plan / subscription
	if search.PlanID != nil {
		whereClause += ` AND EXISTS (SELECT 1 FROM subscriptions s WHERE s.user_id = u.id AND s.plan_id = $` + itoa(argNum) + `)`
		args = append(args, search.PlanID.UUID)
		argNum++
	}
	if search.SubscriptionStatus != "" {
		whereClause += ` AND EXISTS (SELECT 1 FROM subscriptions s WHERE s.user_id = u.id AND s.status = $` + itoa(argNum) + `)`
		args = append(args, search.SubscriptionStatus)
		argNum++
	}
	if search.IsEnterprise {
		whereClause += ` AND EXISTS (SELECT 1 FROM subscriptions s WHERE s.user_id = u.id AND s.is_enterprise = TRUE)`
	}
	if search.HasSubscription {
		whereClause += ` AND EXISTS (SELECT 1 FROM subscriptions s WHERE s.user_id = u.id)`
	}
	if search.HasActiveSubscription {
		whereClause += ` AND EXISTS (SELECT 1 FROM subscriptions s WHERE s.user_id = u.id AND s.status IN ('active','trialing'))`
	}

	// Account state
	if search.OnboardingCompleted {
		whereClause += ` AND u.onboarding_completed_at IS NOT NULL`
	}
	if search.DeletionScheduled {
		whereClause += ` AND u.deletion_scheduled_at IS NOT NULL`
	}
	if search.HasAvatar {
		whereClause += ` AND u.avatar_url IS NOT NULL`
	}
	if search.HasActiveCampaign {
		whereClause += ` AND EXISTS (SELECT 1 FROM campaigns c WHERE c.user_id = u.id AND c.status = 'active')`
	}
	if search.HasBanRecord {
		whereClause += ` AND EXISTS (SELECT 1 FROM user_bans ub WHERE ub.user_id = u.id)`
	}
	if search.HasDedicatedWorker {
		whereClause += ` AND EXISTS (SELECT 1 FROM dedicated_worker_assignments dwa JOIN organizations o ON o.id = dwa.organization_id WHERE o.owner_user_id = u.id AND dwa.released_at IS NULL)`
	}

	// Count / numeric ranges
	addInt(`(SELECT COUNT(*) FROM organization_members om WHERE om.user_id = u.id) >= $%d`, search.OrgCountMin)
	addInt(`(SELECT COUNT(*) FROM organization_members om WHERE om.user_id = u.id) <= $%d`, search.OrgCountMax)
	addInt(`(SELECT COUNT(*) FROM email_accounts ea WHERE ea.user_id = u.id) >= $%d`, search.EmailAccountCountMin)
	addInt(`(SELECT COUNT(*) FROM email_accounts ea WHERE ea.user_id = u.id) <= $%d`, search.EmailAccountCountMax)
	addInt(`(SELECT COUNT(*) FROM campaigns c WHERE c.user_id = u.id) >= $%d`, search.CampaignCountMin)
	addInt(`(SELECT COUNT(*) FROM campaigns c WHERE c.user_id = u.id) <= $%d`, search.CampaignCountMax)
	addInt(`u.max_organizations >= $%d`, search.MaxOrganizationsMin)
	addInt(`u.max_organizations <= $%d`, search.MaxOrganizationsMax)

	// Date ranges
	addAfter("u.created_at", search.CreatedAfter)
	addBefore("u.created_at", search.CreatedBefore)
	addAfter("u.admin_granted_at", search.AdminGrantedAfter)
	addBefore("u.admin_granted_at", search.AdminGrantedBefore)
	addAfter("u.banned_at", search.BannedAfter)
	addBefore("u.banned_at", search.BannedBefore)
	addAfter("u.updated_at", search.UpdatedAfter)
	addBefore("u.updated_at", search.UpdatedBefore)

	offset := search.Offset

	orderBy := "ORDER BY u.created_at DESC, u.id DESC"
	if search.SortBy != "" {
		dir := " ASC"
		if search.SortDesc {
			dir = " DESC"
		}
		switch search.SortBy {
		case "created_at":
			orderBy = "ORDER BY u.created_at" + dir + ", u.id" + dir
		case "email":
			orderBy = "ORDER BY u.email" + dir + ", u.id" + dir
		case "name":
			orderBy = "ORDER BY u.first_name" + dir + ", u.last_name" + dir + ", u.id" + dir
		}
	}

	args = append(args, limit+1)

	query := `
		SELECT
			u.id, u.first_name, u.last_name, u.email, u.max_organizations, u.free_trial_used,
			u.admin_permissions, u.admin_granted_at, u.admin_granted_by, u.banned_at,
			u.login_code_exempt, u.login_code_exempt_reason, u.login_code_exempt_at, u.password_expires_at,
			u.created_at, u.updated_at,
			(SELECT COUNT(*) FROM organization_members om WHERE om.user_id = u.id) as org_count,
			(SELECT COUNT(*) FROM email_accounts ea WHERE ea.user_id = u.id) as email_count,
			(SELECT COUNT(*) FROM campaigns c WHERE c.user_id = u.id) as campaign_count
		FROM users u
		` + whereClause + `
		` + orderBy + `
		` + adminLimitOffset("$"+itoa(argNum), offset)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	// Every list this file builds is made rather than declared: a nil slice
	// marshals to JSON null, and the panel reads .length off these without a
	// guard, so an empty result took the page down instead of showing "none".
	users := make([]models.AdminUserDetail, 0)
	for rows.Next() {
		var u models.AdminUserDetail
		err := rows.Scan(
			&u.ID, &u.FirstName, &u.LastName, &u.Email, &u.MaxOrganizations, &u.FreeTrialUsed,
			&u.AdminPermissions, &u.AdminGrantedAt, &u.AdminGrantedBy, &u.BannedAt,
			&u.LoginCodeExempt, &u.LoginCodeExemptReason, &u.LoginCodeExemptAt, &u.PasswordExpiresAt,
			&u.CreatedAt, &u.UpdatedAt,
			&u.OrganizationCount, &u.EmailAccountCount, &u.CampaignCount,
		)
		if err != nil {
			return nil, err
		}
		users = append(users, u)
	}

	result := &models.AdminUsersResult{
		Data: users,
		Pagination: models.Pagination{
			HasMore: len(users) > limit,
		},
	}

	if len(users) > limit {
		result.Data = users[:limit]
		result.Pagination.NextCursor = adminNextCursor(offset, limit)
	}

	// Get total count
	countQuery := `SELECT COUNT(*) FROM users u ` + whereClause
	var total int64
	if err := r.db.QueryRow(ctx, countQuery, args[:len(args)-1]...).Scan(&total); err == nil {
		result.Pagination.Total = &total
	}

	return result, nil
}

// GetUserDetail gets detailed user information
func (r *adminRepository) GetUserDetail(ctx context.Context, userID uuid.UUID) (*models.AdminUserDetail, error) {
	query := `
		SELECT
			u.id, u.first_name, u.last_name, u.email, u.max_organizations, u.free_trial_used,
			u.admin_permissions, u.admin_granted_at, u.admin_granted_by, u.banned_at,
			u.login_code_exempt, u.login_code_exempt_reason, u.login_code_exempt_at, u.password_expires_at,
			u.created_at, u.updated_at,
			(SELECT COUNT(*) FROM organization_members om WHERE om.user_id = u.id) as org_count,
			(SELECT COUNT(*) FROM email_accounts ea WHERE ea.user_id = u.id) as email_count,
			(SELECT COUNT(*) FROM campaigns c WHERE c.user_id = u.id) as campaign_count
		FROM users u
		WHERE u.id = $1
	`

	var u models.AdminUserDetail
	err := r.db.QueryRow(ctx, query, userID).Scan(
		&u.ID, &u.FirstName, &u.LastName, &u.Email, &u.MaxOrganizations, &u.FreeTrialUsed,
		&u.AdminPermissions, &u.AdminGrantedAt, &u.AdminGrantedBy, &u.BannedAt,
		&u.LoginCodeExempt, &u.LoginCodeExemptReason, &u.LoginCodeExemptAt, &u.PasswordExpiresAt,
		&u.CreatedAt, &u.UpdatedAt,
		&u.OrganizationCount, &u.EmailAccountCount, &u.CampaignCount,
	)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &u, nil
}

// GetUserPreview gets a complete preview of a user's account. A section that
// fails is an error, not an empty list: that is what hid the mailbox bug.
func (r *adminRepository) GetUserPreview(ctx context.Context, userID uuid.UUID) (*models.AdminUserPreview, error) {
	user, err := r.GetUserDetail(ctx, userID)
	if err != nil {
		return nil, err
	}
	if user == nil {
		return nil, nil
	}

	// Empty slices, not nil: a nil slice marshals to JSON null, and the panel
	// reads .length off each of these without a guard.
	preview := &models.AdminUserPreview{
		User:          *user,
		Organizations: []models.Organization{},
		Subscriptions: []models.Subscription{},
		EmailAccounts: []models.AdminWorkerEmail{},
		RecentBans:    []models.UserBan{},
	}

	// Get organizations
	orgQuery := `
		SELECT o.id, o.name, o.slug, o.owner_user_id, o.created_at, o.updated_at
		FROM organizations o
		JOIN organization_members om ON om.organization_id = o.id
		WHERE om.user_id = $1
	`
	orgRows, err := r.db.Query(ctx, orgQuery, userID)
	if err != nil {
		return nil, err
	}
	defer orgRows.Close()
	for orgRows.Next() {
		var org models.Organization
		if err := orgRows.Scan(&org.ID, &org.Name, &org.Slug, &org.OwnerUserID, &org.CreatedAt, &org.UpdatedAt); err != nil {
			return nil, err
		}
		preview.Organizations = append(preview.Organizations, org)
	}
	if err := orgRows.Err(); err != nil {
		return nil, err
	}

	// Get subscriptions
	subQuery := `
		SELECT s.id, s.user_id, s.organization_id, s.plan_id, s.stripe_customer_id,
			s.stripe_subscription_id, s.stripe_price_id, s.status,
			s.current_period_start, s.current_period_end, s.cancel_at_period_end,
			s.canceled_at, s.trial_start, s.trial_end,
			s.free_trial_started_at, s.free_trial_ends_at, s.is_enterprise,
			s.created_at, s.updated_at
		FROM subscriptions s
		WHERE s.user_id = $1
	`
	subRows, err := r.db.Query(ctx, subQuery, userID)
	if err != nil {
		return nil, err
	}
	defer subRows.Close()
	for subRows.Next() {
		var sub models.Subscription
		if err := subRows.Scan(
			&sub.ID, &sub.UserID, &sub.OrganizationID, &sub.PlanID, &sub.StripeCustomerID,
			&sub.StripeSubscriptionID, &sub.StripePriceID, &sub.Status,
			&sub.CurrentPeriodStart, &sub.CurrentPeriodEnd, &sub.CancelAtPeriodEnd,
			&sub.CanceledAt, &sub.TrialStart, &sub.TrialEnd,
			&sub.FreeTrialStartedAt, &sub.FreeTrialEndsAt, &sub.IsEnterprise,
			&sub.CreatedAt, &sub.UpdatedAt,
		); err != nil {
			return nil, err
		}
		preview.Subscriptions = append(preview.Subscriptions, sub)
	}
	if err := subRows.Err(); err != nil {
		return nil, err
	}

	// Get email accounts. user_id is uuid, not text.
	emailQuery := `
		SELECT id, email, user_id, organization_id, status, provider,
			warmup IS NOT NULL as warmup_enabled, last_synced_at
		FROM email_accounts
		WHERE user_id = $1
		ORDER BY created_at DESC
	`
	emailRows, err := r.db.Query(ctx, emailQuery, userID)
	if err != nil {
		return nil, err
	}
	defer emailRows.Close()
	for emailRows.Next() {
		var email models.AdminWorkerEmail
		if err := emailRows.Scan(
			&email.ID, &email.Email, &email.UserID, &email.OrganizationID,
			&email.Status, &email.Provider, &email.WarmupEnabled, &email.LastSyncedAt,
		); err != nil {
			return nil, err
		}
		preview.EmailAccounts = append(preview.EmailAccounts, email)
	}
	if err := emailRows.Err(); err != nil {
		return nil, err
	}

	// Get recent bans
	bans, err := r.GetUserBans(ctx, userID)
	if err != nil {
		return nil, err
	}
	if len(bans) > 5 {
		bans = bans[:5]
	}
	preview.RecentBans = bans

	// Get rate limits
	limits, err := r.GetUserRateLimits(ctx, userID)
	if err != nil {
		return nil, err
	}
	preview.RateLimits = limits

	return preview, nil
}

// GrantBootstrapAdmin grants admin permissions with no granter. It exists for
// the first owner of a fresh install, where by definition no admin exists to
// do the granting, and admin_granted_by has a foreign key to users so it must
// be NULL rather than a zero UUID.
func (r *adminRepository) GrantBootstrapAdmin(ctx context.Context, userID uuid.UUID, permissions uint32) error {
	const query = `
		UPDATE users SET
			admin_permissions = $2,
			admin_granted_at = NOW(),
			admin_granted_by = NULL,
			updated_at = NOW()
		WHERE id = $1
	`
	_, err := r.db.Exec(ctx, query, userID, permissions)
	return err
}

// UpdateUserAdminPermissions updates a user's admin permissions
func (r *adminRepository) UpdateUserAdminPermissions(ctx context.Context, userID uuid.UUID, permissions uint32, grantedBy uuid.UUID) error {
	var grantedAt *time.Time
	var grantedByPtr *uuid.UUID
	if permissions > 0 {
		now := time.Now()
		grantedAt = &now
		grantedByPtr = &grantedBy
	}

	query := `
		UPDATE users SET
			admin_permissions = $2,
			admin_granted_at = $3,
			admin_granted_by = $4,
			updated_at = NOW()
		WHERE id = $1
	`
	_, err := r.db.Exec(ctx, query, userID, permissions, grantedAt, grantedByPtr)
	return err
}

// BanUser bans a user. Scope is the BanScope bitmask describing which
// actions are blocked while banned. Callers should pass a non-zero
// scope; the handler defaults to BanScopeLogin if missing.
func (r *adminRepository) BanUser(ctx context.Context, userID, bannedBy uuid.UUID, reason string, scope uint32) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	// Update user — stamp banned_at and the scope together so any
	// caller that only checks banned_at sees the existing "fully banned"
	// behavior unless they explicitly read ban_scope.
	_, err = tx.Exec(ctx, `UPDATE users SET banned_at = NOW(), ban_scope = $2, updated_at = NOW() WHERE id = $1`, userID, scope)
	if err != nil {
		return err
	}

	// Create ban record
	_, err = tx.Exec(ctx, `
		INSERT INTO user_bans (user_id, banned_by, reason, banned_at)
		VALUES ($1, $2, $3, NOW())
	`, userID, bannedBy, reason)
	if err != nil {
		return err
	}

	return tx.Commit(ctx)
}

// UnbanUser unbans a user
func (r *adminRepository) UnbanUser(ctx context.Context, userID, unbannedBy uuid.UUID, reason string) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	// Update user — clear both banned_at and ban_scope so subsequent
	// auth + send checks see a clean account.
	_, err = tx.Exec(ctx, `UPDATE users SET banned_at = NULL, ban_scope = 0, updated_at = NOW() WHERE id = $1`, userID)
	if err != nil {
		return err
	}

	// Update most recent ban record
	_, err = tx.Exec(ctx, `
		UPDATE user_bans SET unbanned_at = NOW(), unbanned_by = $2, unban_reason = $3
		WHERE user_id = $1 AND unbanned_at IS NULL
	`, userID, unbannedBy, reason)
	if err != nil {
		return err
	}

	return tx.Commit(ctx)
}

// GetUserBans gets the ban history for a user
func (r *adminRepository) GetUserBans(ctx context.Context, userID uuid.UUID) ([]models.UserBan, error) {
	query := `
		SELECT ub.id, ub.user_id, ub.banned_by, ub.reason, ub.banned_at,
			ub.unbanned_at, ub.unbanned_by, ub.unban_reason,
			COALESCE(bu.id, '00000000-0000-0000-0000-000000000000'::uuid), COALESCE(bu.first_name, ''), COALESCE(bu.last_name, ''), COALESCE(bu.email, ''),
			uu.id, uu.first_name, uu.last_name, uu.email
		FROM user_bans ub
		LEFT JOIN users bu ON bu.id = ub.banned_by
		LEFT JOIN users uu ON uu.id = ub.unbanned_by
		WHERE ub.user_id = $1
		ORDER BY ub.banned_at DESC
	`
	rows, err := r.db.Query(ctx, query, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	bans := make([]models.UserBan, 0)
	for rows.Next() {
		var ban models.UserBan
		var bannedByUser models.AdminUserSummary
		var unbannedByID, unbannedByFirstName, unbannedByLastName, unbannedByEmail *string

		err := rows.Scan(
			&ban.ID, &ban.UserID, &ban.BannedBy, &ban.Reason, &ban.BannedAt,
			&ban.UnbannedAt, &ban.UnbannedBy, &ban.UnbanReason,
			&bannedByUser.ID, &bannedByUser.FirstName, &bannedByUser.LastName, &bannedByUser.Email,
			&unbannedByID, &unbannedByFirstName, &unbannedByLastName, &unbannedByEmail,
		)
		if err != nil {
			return nil, err
		}

		// An admin whose account was deleted has no summary.
		if bannedByUser.ID != uuid.Nil {
			ban.BannedByUser = &bannedByUser
		}
		if unbannedByID != nil {
			id, _ := uuid.Parse(*unbannedByID)
			ban.UnbannedByUser = &models.AdminUserSummary{
				ID:        id,
				FirstName: *unbannedByFirstName,
				LastName:  *unbannedByLastName,
				Email:     *unbannedByEmail,
			}
		}

		bans = append(bans, ban)
	}

	return bans, nil
}

// GetUserEmails gets email accounts belonging to a user
func (r *adminRepository) GetUserEmails(ctx context.Context, userID uuid.UUID, offset, limit int) ([]models.AdminWorkerEmail, *models.Pagination, error) {
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{userID, limit + 1}
	// email_accounts.user_id is uuid; casting it to text made every call fail.
	whereClause := "WHERE ea.user_id = $1"

	query := `
		SELECT ea.id, ea.email, ea.user_id, ea.organization_id,
			ea.status, ea.provider, ea.warmup IS NOT NULL, ea.last_synced_at
		FROM email_accounts ea
		` + whereClause + `
		ORDER BY ea.created_at DESC, ea.id DESC
		` + adminLimitOffset("$2", offset)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()

	emails := make([]models.AdminWorkerEmail, 0)
	for rows.Next() {
		var e models.AdminWorkerEmail
		err := rows.Scan(
			&e.ID, &e.Email, &e.UserID, &e.OrganizationID,
			&e.Status, &e.Provider, &e.WarmupEnabled, &e.LastSyncedAt,
		)
		if err != nil {
			return nil, nil, err
		}
		emails = append(emails, e)
	}

	pagination := &models.Pagination{
		HasMore: len(emails) > limit,
	}

	if len(emails) > limit {
		emails = emails[:limit]
		pagination.NextCursor = adminNextCursor(offset, limit)
	}

	return emails, pagination, nil
}

// ListAdmins lists all admin users
func (r *adminRepository) ListAdmins(ctx context.Context, offset, limit int) (*models.AdminsResult, error) {
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{limit + 1}
	whereClause := "WHERE u.admin_permissions > 0"

	query := `
		SELECT u.id, u.first_name, u.last_name, u.email, u.admin_permissions,
			u.admin_granted_at, u.admin_granted_by,
			gu.id, gu.first_name, gu.last_name, gu.email
		FROM users u
		LEFT JOIN users gu ON gu.id = u.admin_granted_by
		` + whereClause + `
		ORDER BY u.admin_granted_at DESC NULLS LAST, u.id DESC
		` + adminLimitOffset("$1", offset)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	admins := make([]models.AdminInfo, 0)
	for rows.Next() {
		var admin models.AdminInfo
		var grantedByID *uuid.UUID
		var grantedByFirstName, grantedByLastName, grantedByEmail *string

		err := rows.Scan(
			&admin.ID, &admin.FirstName, &admin.LastName, &admin.Email, &admin.AdminPermissions,
			&admin.AdminGrantedAt, &admin.AdminGrantedBy,
			&grantedByID, &grantedByFirstName, &grantedByLastName, &grantedByEmail,
		)
		if err != nil {
			return nil, err
		}

		if grantedByID != nil {
			admin.GrantedByUser = &models.AdminUserSummary{
				ID:        *grantedByID,
				FirstName: *grantedByFirstName,
				LastName:  *grantedByLastName,
				Email:     *grantedByEmail,
			}
		}

		admins = append(admins, admin)
	}

	result := &models.AdminsResult{
		Data: admins,
		Pagination: models.Pagination{
			HasMore: len(admins) > limit,
		},
	}

	if len(admins) > limit {
		result.Data = admins[:limit]
		result.Pagination.NextCursor = adminNextCursor(offset, limit)
	}

	return result, nil
}

// ListWorkers lists all workers with details
func (r *adminRepository) ListWorkers(ctx context.Context, offset, limit int) (*models.AdminWorkersResult, error) {
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{limit + 1}

	query := `
		SELECT w.id, n.name, n.notes, n.address, n.active,
			n.region,
			w.created_at, w.updated_at,
			(SELECT COUNT(*) FROM email_accounts ea WHERE ea.worker_id = w.id) as connected_emails
		FROM workers w
		JOIN fleet_nodes n ON n.id = w.id
		ORDER BY w.created_at DESC, w.id DESC
		` + adminLimitOffset("$1", offset)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	workers := make([]models.AdminWorkerDetail, 0)
	for rows.Next() {
		var w models.AdminWorkerDetail
		err := rows.Scan(
			&w.ID, &w.Name, &w.Notes, &w.IPAddr, &w.Active,
			&w.Region,
			&w.CreatedAt, &w.UpdatedAt,
			&w.ConnectedEmails,
		)
		if err != nil {
			return nil, err
		}
		workers = append(workers, w)
	}

	result := &models.AdminWorkersResult{
		Data: workers,
		Pagination: models.Pagination{
			HasMore: len(workers) > limit,
		},
	}

	if len(workers) > limit {
		result.Data = workers[:limit]
		result.Pagination.NextCursor = adminNextCursor(offset, limit)
	}

	return result, nil
}

// GetWorkerDetail gets detailed worker information
func (r *adminRepository) GetWorkerDetail(ctx context.Context, workerID uuid.UUID) (*models.AdminWorkerDetail, error) {
	query := `
		SELECT w.id, n.name, n.notes, n.address, n.active,
			n.region,
			w.created_at, w.updated_at,
			(SELECT COUNT(*) FROM email_accounts ea WHERE ea.worker_id = w.id) as connected_emails,
			(SELECT COUNT(*) FROM email_accounts ea WHERE ea.worker_id = w.id AND ea.warmup IS NOT NULL) as warmup_emails
		FROM workers w
		JOIN fleet_nodes n ON n.id = w.id
		WHERE w.id = $1
	`

	var w models.AdminWorkerDetail
	err := r.db.QueryRow(ctx, query, workerID).Scan(
		&w.ID, &w.Name, &w.Notes, &w.IPAddr, &w.Active,
		&w.Region,
		&w.CreatedAt, &w.UpdatedAt,
		&w.ConnectedEmails, &w.WarmupEmails,
	)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &w, nil
}

// UpdateWorker updates a worker
// UpdateWorker applies the handful of things an operator may set on a worker.
// All of them describe the machine rather than the mail it carries, so all of
// them live on the node; `workers` holds only derived placement state, which
// nobody edits by hand.
func (r *adminRepository) UpdateWorker(ctx context.Context, workerID uuid.UUID, update *models.AdminUpdateWorker) error {
	setClauses := []string{"updated_at = now()"}
	args := []interface{}{workerID}
	argNum := 2

	if update.Name != nil {
		setClauses = append(setClauses, "name = $"+itoa(argNum))
		args = append(args, *update.Name)
		argNum++
	}
	if update.Notes != nil {
		setClauses = append(setClauses, "notes = $"+itoa(argNum))
		args = append(args, *update.Notes)
		argNum++
	}
	if update.Region != nil {
		setClauses = append(setClauses, "region = $"+itoa(argNum))
		args = append(args, *update.Region)
		argNum++
	}
	if update.Active != nil {
		setClauses = append(setClauses, "active = $"+itoa(argNum))
		args = append(args, *update.Active)
		argNum++
	}
	if len(setClauses) == 1 {
		return nil // nothing to change
	}

	query := "UPDATE fleet_nodes SET " + joinStrings(setClauses, ", ") + " WHERE id = $1"
	_, err := r.db.Exec(ctx, query, args...)
	return err
}

// GetWorkerEmails gets emails connected to a worker
func (r *adminRepository) GetWorkerEmails(ctx context.Context, workerID uuid.UUID, beforeAt time.Time, beforeID uuid.UUID, limit int) ([]models.AdminWorkerEmail, *models.Pagination, error) {
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{workerID, limit + 1}
	whereClause := "WHERE ea.worker_id = $1"
	if beforeID != uuid.Nil {
		whereClause += ` AND (ea.created_at, ea.id) < ($3, $4)`
		args = append(args, beforeAt, beforeID)
	}

	// Health is the mailbox's standing (pool row, or what Warmbly Cloud
	// reported), as the risk rebalancer reads it. risk_band is the resolved tier.
	query := `
		SELECT ea.id, ea.email, ea.user_id::uuid, ea.organization_id,
			ea.status, ea.provider, ea.warmup IS NOT NULL, ea.last_synced_at,
			COALESCE(ea.risk_band, 'clean'::email_risk_band)::text,
			ea.risk_evaluated_at,
			COALESCE(wh.health_state, '')::text,
			wh.blocked_until, ea.created_at
		FROM email_accounts ea
		LEFT JOIN LATERAL (` + warmupStandingSQL("ea.id") + `
		) wh ON true
		` + whereClause + `
		ORDER BY ea.created_at DESC, ea.id DESC
		LIMIT $2
	`

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()

	emails := make([]models.AdminWorkerEmail, 0)
	for rows.Next() {
		var e models.AdminWorkerEmail
		err := rows.Scan(
			&e.ID, &e.Email, &e.UserID, &e.OrganizationID,
			&e.Status, &e.Provider, &e.WarmupEnabled, &e.LastSyncedAt,
			&e.RiskBand, &e.RiskEvaluatedAt, &e.WarmupHealth, &e.BlockedUntil, &e.CreatedAt,
		)
		if err != nil {
			return nil, nil, err
		}
		emails = append(emails, e)
	}

	pagination := &models.Pagination{
		HasMore: len(emails) > limit,
	}

	if len(emails) > limit {
		emails = emails[:limit]
		pagination.NextCursor = paging.EncodeTime(emails[limit-1].CreatedAt, emails[limit-1].ID)
	}

	return emails, pagination, nil
}

// GetWorkerStats gets statistics for a worker
func (r *adminRepository) GetWorkerStats(ctx context.Context, workerID uuid.UUID) (*models.WorkerStats, error) {
	stats := &models.WorkerStats{
		WorkerID: workerID,
	}

	query := `
		SELECT
			COUNT(*) FILTER (WHERE t.status = 'completed') AS total_sent,
			COUNT(*) FILTER (WHERE t.status = 'completed' AND t.completed_at >= CURRENT_DATE) AS sent_today,
			COUNT(*) FILTER (WHERE t.status = 'completed' AND t.completed_at >= date_trunc('week', CURRENT_DATE)) AS sent_this_week,
			COALESCE(AVG(EXTRACT(EPOCH FROM (t.completed_at - t.scheduled_at)) * 1000)
				FILTER (WHERE t.status = 'completed' AND t.completed_at IS NOT NULL AND t.scheduled_at IS NOT NULL), 0) AS avg_delivery_ms,
			CASE
				WHEN COUNT(*) FILTER (WHERE t.status IN ('completed', 'failed', 'dead_lettered')) > 0
				THEN COUNT(*) FILTER (WHERE t.status = 'completed')::float / COUNT(*) FILTER (WHERE t.status IN ('completed', 'failed', 'dead_lettered'))::float * 100
				ELSE 100
			END AS success_rate,
			COUNT(*) FILTER (WHERE t.status = 'pending') AS queue_depth
		FROM tasks t
		JOIN email_accounts ea ON ea.id = t.email_account_id
		WHERE ea.worker_id = $1
	`

	err := r.db.QueryRow(ctx, query, workerID).Scan(
		&stats.TotalEmailsSent,
		&stats.EmailsSentToday,
		&stats.EmailsSentThisWeek,
		&stats.AverageDeliveryTime,
		&stats.SuccessRate,
		&stats.QueueDepth,
	)
	if err != nil {
		return nil, err
	}

	return stats, nil
}

// ReassignEmails reassigns emails to a new worker
func (r *adminRepository) ReassignEmails(ctx context.Context, emailIDs []uuid.UUID, newWorkerID uuid.UUID) error {
	_, err := r.db.Exec(ctx, `
		UPDATE email_accounts SET worker_id = $1, updated_at = NOW()
		WHERE id = ANY($2) AND NOT `+instanceExecutedSQL("email_accounts.id")+`
	`, newWorkerID, emailIDs)
	return err
}

// ListWarmupPools lists all warmup pools with participant counts
func (r *adminRepository) ListWarmupPools(ctx context.Context) ([]models.WarmupPoolInfo, error) {
	query := `
		SELECT
			wp.pool_type::text,
			COUNT(wpp.email_account_id) AS total,
			COUNT(wpp.email_account_id) FILTER (
				WHERE wpp.health_state IN ('healthy', 'watch', 'throttled')
				AND wpp.blocked_at IS NULL
			) AS active,
			COUNT(wpp.email_account_id) FILTER (
				WHERE wpp.health_state IN ('quarantined', 'blocked')
				OR wpp.blocked_at IS NOT NULL
			) AS blocked
		FROM warmup_pools wp
		LEFT JOIN warmup_pool_participants wpp ON wpp.pool_id = wp.id
		GROUP BY wp.pool_type
		ORDER BY wp.pool_type
	`
	rows, err := r.db.Query(ctx, query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	pools := make([]models.WarmupPoolInfo, 0)
	for rows.Next() {
		var p models.WarmupPoolInfo
		if err := rows.Scan(&p.Type, &p.TotalParticipants, &p.ActiveParticipants, &p.BlockedCount); err != nil {
			return nil, err
		}
		pools = append(pools, p)
	}
	return pools, rows.Err()
}

// GetPoolParticipants gets participants in a warmup pool
func (r *adminRepository) GetPoolParticipants(ctx context.Context, poolType string, offset, limit int) (*models.WarmupPoolParticipantsResult, error) {
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{poolType, limit + 1}
	whereClause := "WHERE wp.pool_type = $1::warmup_pool_type"

	query := `
		SELECT
			wpp.email_account_id, ea.email, ea.user_id::uuid,
			wpp.joined_at,
			wpp.blocked_at IS NOT NULL OR wpp.health_state IN ('quarantined', 'blocked'),
			wpp.blocked_at,
			COALESCE((SELECT SUM(ws.emails_sent) FROM warmup_statistics ws WHERE ws.email_account_id = wpp.email_account_id), 0),
			COALESCE((SELECT COUNT(*) FROM warmup_tokens wt WHERE wt.recipient_account_id = wpp.email_account_id AND wt.consumed_at IS NOT NULL), 0)
		FROM warmup_pool_participants wpp
		JOIN warmup_pools wp ON wpp.pool_id = wp.id
		JOIN email_accounts ea ON ea.id = wpp.email_account_id
		` + whereClause + `
		ORDER BY wpp.joined_at DESC, wpp.email_account_id DESC
		` + adminLimitOffset("$2", offset)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	participants := make([]models.WarmupPoolParticipant, 0)
	for rows.Next() {
		var p models.WarmupPoolParticipant
		if err := rows.Scan(
			&p.ID, &p.Email, &p.UserID,
			&p.JoinedAt,
			&p.IsBlocked, &p.BlockedAt,
			&p.EmailsSent, &p.EmailsReceived,
		); err != nil {
			return nil, err
		}
		participants = append(participants, p)
	}

	result := &models.WarmupPoolParticipantsResult{
		Data: participants,
		Pagination: models.Pagination{
			HasMore: len(participants) > limit,
		},
	}
	if len(participants) > limit {
		result.Data = participants[:limit]
		result.Pagination.NextCursor = adminNextCursor(offset, limit)
	}

	return result, nil
}

// ListBlockedAccounts lists blocked warmup accounts
func (r *adminRepository) ListBlockedAccounts(ctx context.Context, offset, limit int) (*models.AdminBlockedAccountsResult, error) {
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{limit + 1}
	whereClause := `WHERE (wpp.health_state IN ('quarantined', 'blocked') OR wpp.blocked_at IS NOT NULL)`

	query := `
		SELECT
			wpp.email_account_id, ea.email, ea.user_id::uuid,
			COALESCE(wpp.blocked_at, wpp.last_health_evaluated_at, wpp.joined_at) AS blocked_at,
			COALESCE(wpp.blocked_reason, wpp.last_health_reason, '') AS block_reason,
			EXISTS(SELECT 1 FROM warmup_appeals wa WHERE wa.email_account_id = wpp.email_account_id AND wa.status = 'pending') AS has_appeal,
			(SELECT wa.status FROM warmup_appeals wa WHERE wa.email_account_id = wpp.email_account_id ORDER BY wa.created_at DESC LIMIT 1) AS appeal_status,
			u.id, u.first_name, u.last_name, u.email
		FROM warmup_pool_participants wpp
		JOIN email_accounts ea ON ea.id = wpp.email_account_id
		JOIN users u ON u.id = ea.user_id::uuid
		` + whereClause + `
		ORDER BY blocked_at DESC, wpp.email_account_id DESC
		` + adminLimitOffset("$1", offset)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	accounts := make([]models.AdminBlockedAccount, 0)
	for rows.Next() {
		var a models.AdminBlockedAccount
		var user models.AdminUserSummary
		var appealStatus *string

		if err := rows.Scan(
			&a.ID, &a.Email, &a.UserID,
			&a.BlockedAt, &a.BlockReason,
			&a.HasAppeal, &appealStatus,
			&user.ID, &user.FirstName, &user.LastName, &user.Email,
		); err != nil {
			return nil, err
		}
		if user.ID != uuid.Nil {
			a.User = &user
		}
		if appealStatus != nil {
			status := models.WarmupAppealStatus(*appealStatus)
			a.AppealStatus = &status
		}
		accounts = append(accounts, a)
	}

	result := &models.AdminBlockedAccountsResult{
		Data: accounts,
		Pagination: models.Pagination{
			HasMore: len(accounts) > limit,
		},
	}
	if len(accounts) > limit {
		result.Data = accounts[:limit]
		result.Pagination.NextCursor = adminNextCursor(offset, limit)
	}

	return result, nil
}

// BlockAccount blocks an account from warmup pools
func (r *adminRepository) BlockAccount(ctx context.Context, accountID uuid.UUID, blockedBy uuid.UUID, reason string) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	// Update health state to blocked in warmup_pool_participants
	_, err = tx.Exec(ctx, `
		UPDATE warmup_pool_participants
		SET blocked_at = NOW(),
		    blocked_reason = $2,
		    health_state = 'blocked',
		    blocked_until = NOW() + INTERVAL '30 days',
		    last_health_reason = $2,
		    last_health_evaluated_at = NOW()
		WHERE email_account_id = $1
	`, accountID, reason)
	if err != nil {
		return err
	}

	// Record the admin action
	_, err = tx.Exec(ctx, `
		INSERT INTO warmup_admin_actions (admin_user_id, email_account_id, action, reason)
		VALUES ($1, $2, 'block', $3)
	`, blockedBy, accountID, reason)
	if err != nil {
		return err
	}

	return tx.Commit(ctx)
}

// UnblockAccount unblocks an account from warmup pools
func (r *adminRepository) UnblockAccount(ctx context.Context, accountID uuid.UUID) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	if _, err := tx.Exec(ctx, `
		UPDATE warmup_pool_participants
		SET blocked_at = NULL,
		    blocked_reason = NULL,
		    health_state = 'healthy',
		    blocked_until = NULL,
		    last_health_reason = 'unblocked by admin',
		    last_health_evaluated_at = NOW(),
		    last_health_score = 0
		WHERE email_account_id = $1
	`, accountID); err != nil {
		return err
	}
	if err := forgiveWarmupStrikes(ctx, tx, accountID); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

// forgiveWarmupStrikes clears the tampering strikes behind a hold an admin
// lifted, or the next health evaluation reimposes it on the same strikes.
func forgiveWarmupStrikes(ctx context.Context, tx pgx.Tx, accountID uuid.UUID) error {
	_, err := tx.Exec(ctx, `DELETE FROM warmup_tampering_events WHERE email_account_id = $1`, accountID)
	return err
}

// ListAppeals lists warmup appeals
func (r *adminRepository) ListAppeals(ctx context.Context, status string, offset, limit int) (*models.WarmupAppealsResult, error) {
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{limit + 1}
	whereClause := "WHERE 1=1"
	argNum := 2

	if status != "" {
		whereClause += " AND wa.status = $" + itoa(argNum)
		args = append(args, status)
		argNum++
	}

	query := `
		SELECT wa.id, wa.email_account_id, wa.user_id, wa.reason, wa.status,
			wa.reviewed_by, wa.reviewed_at, wa.review_notes, wa.created_at,
			COALESCE(u.id, '00000000-0000-0000-0000-000000000000'::uuid), COALESCE(u.first_name, ''), COALESCE(u.last_name, ''), COALESCE(u.email, '')
		FROM warmup_appeals wa
		LEFT JOIN users u ON u.id = wa.user_id
		` + whereClause + `
		ORDER BY wa.created_at DESC, wa.id DESC
		` + adminLimitOffset("$1", offset)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	appeals := make([]models.WarmupAppeal, 0)
	for rows.Next() {
		var a models.WarmupAppeal
		var user models.AdminUserSummary

		err := rows.Scan(
			&a.ID, &a.EmailAccountID, &a.UserID, &a.Reason, &a.Status,
			&a.ReviewedBy, &a.ReviewedAt, &a.ReviewNotes, &a.CreatedAt,
			&user.ID, &user.FirstName, &user.LastName, &user.Email,
		)
		if err != nil {
			return nil, err
		}

		if user.ID != uuid.Nil {
			a.User = &user
		}
		appeals = append(appeals, a)
	}

	result := &models.WarmupAppealsResult{
		Data: appeals,
		Pagination: models.Pagination{
			HasMore: len(appeals) > limit,
		},
	}

	if len(appeals) > limit {
		result.Data = appeals[:limit]
		result.Pagination.NextCursor = adminNextCursor(offset, limit)
	}

	return result, nil
}

// GetAppeal gets a specific appeal
func (r *adminRepository) GetAppeal(ctx context.Context, appealID uuid.UUID) (*models.WarmupAppeal, error) {
	query := `
		SELECT wa.id, wa.email_account_id, wa.user_id, wa.reason, wa.status,
			wa.reviewed_by, wa.reviewed_at, wa.review_notes, wa.created_at,
			COALESCE(u.id, '00000000-0000-0000-0000-000000000000'::uuid), COALESCE(u.first_name, ''), COALESCE(u.last_name, ''), COALESCE(u.email, '')
		FROM warmup_appeals wa
		LEFT JOIN users u ON u.id = wa.user_id
		WHERE wa.id = $1
	`

	var a models.WarmupAppeal
	var user models.AdminUserSummary

	err := r.db.QueryRow(ctx, query, appealID).Scan(
		&a.ID, &a.EmailAccountID, &a.UserID, &a.Reason, &a.Status,
		&a.ReviewedBy, &a.ReviewedAt, &a.ReviewNotes, &a.CreatedAt,
		&user.ID, &user.FirstName, &user.LastName, &user.Email,
	)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}

	if user.ID != uuid.Nil {
		a.User = &user
	}
	return &a, nil
}

// ReviewAppeal reviews a warmup appeal
func (r *adminRepository) ReviewAppeal(ctx context.Context, appealID uuid.UUID, reviewedBy uuid.UUID, approved bool, notes string) error {
	status := models.WarmupAppealStatusRejected
	if approved {
		status = models.WarmupAppealStatusApproved
	}

	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	// Update appeal
	_, err = tx.Exec(ctx, `
		UPDATE warmup_appeals SET
			status = $2, reviewed_by = $3, reviewed_at = NOW(), review_notes = $4
		WHERE id = $1
	`, appealID, status, reviewedBy, notes)
	if err != nil {
		return err
	}

	// If approved, unblock the account
	if approved {
		var accountID uuid.UUID
		err = tx.QueryRow(ctx, `SELECT email_account_id FROM warmup_appeals WHERE id = $1`, appealID).Scan(&accountID)
		if err == nil {
			_, err = tx.Exec(ctx, `
				UPDATE warmup_pool_participants
				SET blocked_at = NULL,
				    blocked_reason = NULL,
				    health_state = 'healthy',
				    blocked_until = NULL,
				    last_health_reason = 'appeal approved',
				    last_health_evaluated_at = NOW(),
				    last_health_score = 0
				WHERE email_account_id = $1
			`, accountID)
			if err != nil {
				return err
			}
			if err := forgiveWarmupStrikes(ctx, tx, accountID); err != nil {
				return err
			}

			_, _ = tx.Exec(ctx, `
				INSERT INTO warmup_admin_actions (admin_user_id, email_account_id, action, reason)
				VALUES ($1, $2, 'unblock', 'appeal approved')
			`, reviewedBy, accountID)
		}
	}

	return tx.Commit(ctx)
}

// SearchCampaigns searches for campaigns with pagination
func (r *adminRepository) SearchCampaigns(ctx context.Context, search *models.AdminCampaignSearch) (*models.AdminCampaignsResult, error) {
	limit := search.Limit
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{}
	argNum := 1
	whereClause := "WHERE 1=1"

	if search.Query != "" {
		whereClause += " AND (c.name ILIKE $" + itoa(argNum) + " OR u.email ILIKE $" + itoa(argNum) + ")"
		args = append(args, "%"+search.Query+"%")
		argNum++
	}

	if search.UserID != nil {
		whereClause += " AND c.user_id = $" + itoa(argNum)
		args = append(args, search.UserID.UUID)
		argNum++
	}

	if search.OrgID != nil {
		whereClause += " AND c.organization_id = $" + itoa(argNum)
		args = append(args, search.OrgID.UUID)
		argNum++
	}

	if search.Status != "" && search.Status != "all" {
		whereClause += " AND c.status::text = $" + itoa(argNum)
		args = append(args, search.Status)
		argNum++
	}

	// Boolean flags.
	if search.OpenTracking {
		whereClause += " AND c.open_tracking = TRUE"
	}
	if search.LinkTracking {
		whereClause += " AND c.link_tracking = TRUE"
	}
	if search.StopOnReply {
		whereClause += " AND c.stop_on_reply = TRUE"
	}
	if search.TextOnly {
		whereClause += " AND c.text_only = TRUE"
	}
	if search.UnsubscribeHeader {
		whereClause += " AND c.unsubscribe_header = TRUE"
	}

	// Relationship existence.
	if search.HasContacts {
		whereClause += " AND EXISTS (SELECT 1 FROM campaign_leads cl WHERE cl.campaign_id = c.id)"
	}
	if search.HasBounces {
		whereClause += " AND EXISTS (SELECT 1 FROM campaign_contact_progress ccp WHERE ccp.campaign_id = c.id AND " + progressBounced + ")"
	}

	addInt := func(frag string, v *int) {
		if v != nil {
			whereClause += " AND " + fmt.Sprintf(frag, argNum)
			args = append(args, *v)
			argNum++
		}
	}
	addAfter := func(col string, v *time.Time) {
		if v != nil {
			whereClause += " AND " + col + " >= $" + itoa(argNum)
			args = append(args, *v)
			argNum++
		}
	}
	addBefore := func(col string, v *time.Time) {
		if v != nil {
			whereClause += " AND " + col + " < ($" + itoa(argNum) + "::timestamptz + INTERVAL '1 day')"
			args = append(args, *v)
			argNum++
		}
	}

	addInt(`c.daily_limit >= $%d`, search.DailyLimitMin)
	addInt(`c.daily_limit <= $%d`, search.DailyLimitMax)
	addInt(`(SELECT COUNT(*) FROM campaign_leads cl WHERE cl.campaign_id = c.id) >= $%d`, search.ContactCountMin)
	addInt(`(SELECT COUNT(*) FROM campaign_leads cl WHERE cl.campaign_id = c.id) <= $%d`, search.ContactCountMax)
	addInt(`(SELECT COUNT(*) FROM campaign_contact_progress ccp WHERE ccp.campaign_id = c.id AND ccp.sent_at IS NOT NULL AND `+progressIsEmailStep("ccp")+`) >= $%d`, search.SentCountMin)
	addInt(`(SELECT COUNT(*) FROM campaign_contact_progress ccp WHERE ccp.campaign_id = c.id AND ccp.sent_at IS NOT NULL AND `+progressIsEmailStep("ccp")+`) <= $%d`, search.SentCountMax)

	if search.CreatedWithin > 0 {
		whereClause += " AND c.created_at >= NOW() - ($" + itoa(argNum) + "::int * INTERVAL '1 day')"
		args = append(args, search.CreatedWithin)
		argNum++
	}
	addAfter("c.created_at", search.CreatedAfter)
	addBefore("c.created_at", search.CreatedBefore)
	addAfter("c.start_date", search.StartDateAfter)
	addBefore("c.start_date", search.StartDateBefore)
	addAfter("c.updated_at", search.UpdatedAfter)
	addBefore("c.updated_at", search.UpdatedBefore)

	offset := search.Offset

	orderCol := "c.created_at"
	switch search.SortBy {
	case "name":
		orderCol = "c.name"
	case "status":
		orderCol = "c.status::text"
	case "updated_at":
		orderCol = "c.updated_at"
	case "daily_limit":
		orderCol = "c.daily_limit"
	case "owner_email":
		orderCol = "u.email"
	case "contact_count":
		orderCol = "(SELECT COUNT(*) FROM campaign_leads cl WHERE cl.campaign_id = c.id)"
	case "sent_count":
		orderCol = "(SELECT COUNT(*) FROM campaign_contact_progress ccp WHERE ccp.campaign_id = c.id AND ccp.sent_at IS NOT NULL AND " + progressIsEmailStep("ccp") + ")"
	}
	orderDir := "DESC"
	if search.SortBy != "" && !search.SortDesc {
		orderDir = "ASC"
	}
	orderBy := "ORDER BY " + orderCol + " " + orderDir + ", c.id DESC"

	args = append(args, limit+1)

	query := `
		SELECT c.id, c.name, c.user_id, c.organization_id, c.status, c.created_at,
			c.start_date, c.end_date,
			u.id, u.first_name, u.last_name, u.email,
			o.id, o.name, o.slug,
			(SELECT COUNT(*) FROM campaign_leads cl WHERE cl.campaign_id = c.id),
			(SELECT COUNT(*) FROM campaign_contact_progress ccp WHERE ccp.campaign_id = c.id AND ccp.sent_at IS NOT NULL AND ` + progressIsEmailStep("ccp") + `),
			(SELECT COUNT(*) FROM campaign_contact_progress ccp WHERE ccp.campaign_id = c.id AND ccp.opened_at IS NOT NULL),
			(SELECT COUNT(*) FROM campaign_contact_progress ccp WHERE ccp.campaign_id = c.id AND ccp.clicked_at IS NOT NULL),
			(SELECT COUNT(*) FROM campaign_contact_progress ccp WHERE ccp.campaign_id = c.id AND ccp.replied_at IS NOT NULL),
			(SELECT COUNT(*) FROM campaign_contact_progress ccp WHERE ccp.campaign_id = c.id AND ` + progressBounced + `)
		FROM campaigns c
		JOIN users u ON u.id = c.user_id
		LEFT JOIN organizations o ON o.id = c.organization_id
		` + whereClause + `
		` + orderBy + `
		` + adminLimitOffset("$"+itoa(argNum), offset)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	campaigns := make([]models.AdminCampaignDetail, 0)
	for rows.Next() {
		var c models.AdminCampaignDetail
		var user models.AdminUserSummary
		var orgID *uuid.UUID
		var orgName *string
		var orgSlug *string

		err := rows.Scan(
			&c.ID, &c.Name, &c.UserID, &c.OrganizationID, &c.Status, &c.CreatedAt,
			&c.StartedAt, &c.StoppedAt,
			&user.ID, &user.FirstName, &user.LastName, &user.Email,
			&orgID, &orgName, &orgSlug,
			&c.TotalContacts, &c.EmailsSent, &c.EmailsOpened, &c.EmailsClicked, &c.EmailsReplied, &c.EmailsBounced,
		)
		if err != nil {
			return nil, err
		}

		c.User = &user
		if orgID != nil {
			c.Organization = &models.Organization{ID: *orgID}
			if orgName != nil {
				c.Organization.Name = *orgName
			}
			c.Organization.Slug = orgSlug
		}
		campaigns = append(campaigns, c)
	}

	result := &models.AdminCampaignsResult{
		Data: campaigns,
		Pagination: models.Pagination{
			HasMore: len(campaigns) > limit,
		},
	}

	if len(campaigns) > limit {
		result.Data = campaigns[:limit]
		result.Pagination.NextCursor = adminNextCursor(offset, limit)
	}

	// Total count for the same filter — drop the trailing LIMIT arg.
	countQuery := `SELECT COUNT(*) FROM campaigns c JOIN users u ON u.id = c.user_id LEFT JOIN organizations o ON o.id = c.organization_id ` + whereClause
	var total int64
	if err := r.db.QueryRow(ctx, countQuery, args[:len(args)-1]...).Scan(&total); err == nil {
		result.Pagination.Total = &total
	}

	return result, nil
}

// GetCampaignDetail gets detailed campaign information
func (r *adminRepository) GetCampaignDetail(ctx context.Context, campaignID uuid.UUID) (*models.AdminCampaignDetail, error) {
	query := `
		SELECT c.id, c.name, c.user_id, c.organization_id, c.status, c.created_at,
			c.start_date, c.end_date,
			u.id, u.first_name, u.last_name, u.email
		FROM campaigns c
		JOIN users u ON u.id = c.user_id
		WHERE c.id = $1
	`

	var c models.AdminCampaignDetail
	var user models.AdminUserSummary

	err := r.db.QueryRow(ctx, query, campaignID).Scan(
		&c.ID, &c.Name, &c.UserID, &c.OrganizationID, &c.Status, &c.CreatedAt,
		&c.StartedAt, &c.StoppedAt,
		&user.ID, &user.FirstName, &user.LastName, &user.Email,
	)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}

	c.User = &user
	return &c, nil
}

// StopCampaign parks a running campaign at 'paused' (campaign_status has no
// 'stopped'), and reports false when it was not in a stoppable state. The status
// test belongs in the UPDATE: a campaign that completes concurrently must not be
// resurrected by a stop that read it as active a moment earlier.
func (r *adminRepository) StopCampaign(ctx context.Context, campaignID uuid.UUID) (bool, error) {
	tag, err := r.db.Exec(ctx, `
		UPDATE campaigns
		SET status = 'paused', last_status_change_at = NOW(), updated_at = NOW()
		WHERE id = $1
		  AND status IN ('active', 'paused', 'paused_no_accounts', 'paused_trial_expired', 'paused_guardrail', 'paused_undeliverable')
	`, campaignID)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() > 0, nil
}

// CreateAuditLog creates an audit log entry
func (r *adminRepository) CreateAuditLog(ctx context.Context, log *models.AdminAuditLog) error {
	detailsJSON, _ := json.Marshal(log.Details)

	// A zero admin is the instance acting on its own; admin_user_id references users, so it is stored as NULL.
	var adminID *uuid.UUID
	if log.AdminUserID != uuid.Nil {
		adminID = &log.AdminUserID
	}

	query := `
		INSERT INTO admin_audit_logs (id, admin_user_id, action, target_type, target_id, details, ip_address, user_agent, created_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
	`
	_, err := r.db.Exec(ctx, query,
		log.ID, adminID, log.Action, log.TargetType, log.TargetID,
		detailsJSON, log.IPAddress, log.UserAgent, log.CreatedAt,
	)
	return err
}

// SearchAuditLogs searches audit logs with filters
func (r *adminRepository) SearchAuditLogs(ctx context.Context, search *models.AdminAuditLogSearch) (*models.AdminAuditLogsResult, error) {
	limit := search.Limit
	if limit <= 0 || limit > 100 {
		limit = 50
	}

	args := []interface{}{}
	argNum := 1
	whereClause := "WHERE 1=1"

	if search.AdminUserID != nil {
		whereClause += " AND al.admin_user_id = $" + itoa(argNum)
		args = append(args, search.AdminUserID.UUID)
		argNum++
	}

	if search.Action != "" {
		whereClause += " AND al.action = $" + itoa(argNum)
		args = append(args, search.Action)
		argNum++
	}

	if search.TargetType != "" {
		whereClause += " AND al.target_type = $" + itoa(argNum)
		args = append(args, search.TargetType)
		argNum++
	}

	if search.TargetID != nil {
		whereClause += " AND al.target_id = $" + itoa(argNum)
		args = append(args, search.TargetID.UUID)
		argNum++
	}

	if search.StartDate != nil {
		whereClause += " AND al.created_at >= $" + itoa(argNum)
		args = append(args, *search.StartDate)
		argNum++
	}

	if search.EndDate != nil {
		// The end date names a whole day, so the bound is the next midnight.
		whereClause += " AND al.created_at < ($" + itoa(argNum) + "::timestamptz + INTERVAL '1 day')"
		args = append(args, *search.EndDate)
		argNum++
	}

	// The log only grows, so it pages on its own order rather than an offset
	// that shifts under an operator who is watching it fill.
	if at, id, xerr := paging.DecodeTimeCursor(search.Cursor); xerr == nil && id != uuid.Nil {
		whereClause += " AND (al.created_at, al.id) < ($" + itoa(argNum) + "::timestamptz, $" + itoa(argNum+1) + "::uuid)"
		args = append(args, at, id)
		argNum += 2
	}

	args = append(args, limit+1)

	query := `
		SELECT al.id, al.admin_user_id, al.action, al.target_type, al.target_id,
			al.details, COALESCE(al.ip_address, ''), COALESCE(al.user_agent, ''), al.created_at,
			COALESCE(u.id, '00000000-0000-0000-0000-000000000000'::uuid), COALESCE(u.first_name, ''), COALESCE(u.last_name, ''), COALESCE(u.email, '')
		FROM admin_audit_logs al
		LEFT JOIN users u ON u.id = al.admin_user_id
		` + whereClause + `
		ORDER BY al.created_at DESC, al.id DESC
		LIMIT $` + itoa(argNum)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	logs := make([]models.AdminAuditLog, 0)
	for rows.Next() {
		var log models.AdminAuditLog
		var user models.AdminUserSummary
		var detailsJSON []byte

		err := rows.Scan(
			&log.ID, &log.AdminUserID, &log.Action, &log.TargetType, &log.TargetID,
			&detailsJSON, &log.IPAddress, &log.UserAgent, &log.CreatedAt,
			&user.ID, &user.FirstName, &user.LastName, &user.Email,
		)
		if err != nil {
			return nil, err
		}

		if len(detailsJSON) > 0 {
			json.Unmarshal(detailsJSON, &log.Details)
		}

		if user.ID != uuid.Nil {
			log.AdminUser = &user
		}
		logs = append(logs, log)
	}

	result := &models.AdminAuditLogsResult{
		Data: logs,
		Pagination: models.Pagination{
			HasMore: len(logs) > limit,
		},
	}

	if len(logs) > limit {
		result.Data = logs[:limit]
		last := logs[limit-1]
		result.Pagination.NextCursor = paging.EncodeTime(last.CreatedAt, last.ID)
	}

	return result, nil
}

// GetPlatformOverview gets high-level platform statistics
func (r *adminRepository) GetPlatformOverview(ctx context.Context) (*models.PlatformOverview, error) {
	overview := &models.PlatformOverview{}
	err := r.db.QueryRow(ctx, `
		WITH confirmed_sends AS (
			SELECT COALESCE(t.send_result_applied_at, t.completed_at) AS sent_at
			FROM tasks t
			WHERE (t.task_type = 'warmup' AND EXISTS (
				SELECT 1 FROM warmup_tokens wt
				WHERE wt.task_id = t.id AND wt.sent_message_id <> ''
			)) OR (t.task_type <> 'warmup' AND t.send_result_state = 'sent'
				AND t.send_result_applied_at IS NOT NULL)
		)
		SELECT COUNT(*), COUNT(*) FILTER (
			WHERE sent_at >= (date_trunc('day', NOW() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC')
			AND sent_at <= NOW()
		)
		FROM confirmed_sends
	`).Scan(&overview.TotalEmailsSent, &overview.EmailsSentToday)
	if err != nil {
		return nil, err
	}

	err = r.db.QueryRow(ctx, `
		SELECT
			(SELECT COUNT(*) FROM users),
			(SELECT COUNT(DISTINCT user_id) FROM sessions
			 WHERE COALESCE(last_refreshed_at, created_at) > NOW() - INTERVAL '30 days'),
			(SELECT COUNT(*) FROM users WHERE created_at >= date_trunc('day', NOW(), 'UTC')),
			(SELECT COUNT(*) FROM users WHERE created_at >= date_trunc('day', NOW(), 'UTC') - INTERVAL '6 days'),
			(SELECT COUNT(*) FROM campaigns),
			(SELECT COUNT(*) FROM campaigns WHERE status = 'active'),
			(SELECT COUNT(*) FROM workers),
			(SELECT COUNT(*) FROM fleet_nodes WHERE role = 'worker' AND active),
			(SELECT COUNT(DISTINCT email_account_id) FROM warmup_pool_participants
			 WHERE health_state IN ('quarantined', 'blocked') OR blocked_at IS NOT NULL),
			(SELECT COUNT(*) FROM warmup_appeals WHERE status = 'pending'),
			(SELECT COUNT(*) FROM subscriptions
			 WHERE stripe_subscription_id IS NOT NULL AND status IN ('active', 'past_due'))
			+ (SELECT COUNT(*) FROM agencies
			   WHERE stripe_subscription_id IS NOT NULL AND status IN ('active', 'past_due')),
			(SELECT COUNT(*) FROM subscriptions
			 WHERE free_trial_ends_at > NOW() AND stripe_subscription_id IS NULL AND managed_at IS NULL
			   AND status NOT IN ('canceled', 'incomplete_expired'))
	`).Scan(
		&overview.TotalUsers, &overview.ActiveUsers, &overview.NewUsersToday, &overview.NewUsersThisWeek,
		&overview.TotalCampaigns, &overview.ActiveCampaigns,
		&overview.TotalWorkers, &overview.ActiveWorkers,
		&overview.WarmupBlockedCount, &overview.PendingAppeals,
		&overview.ActiveSubscriptions, &overview.TrialingUsers,
	)
	if err != nil {
		return nil, err
	}
	return overview, nil
}

// GetDailyEmailStats reads the per-mailbox warmup and per-campaign daily
// counters, one row for every day from startDate to endDate.
func (r *adminRepository) GetDailyEmailStats(ctx context.Context, startDate, endDate time.Time) ([]models.DailyEmailStats, error) {
	rows, err := r.db.Query(ctx, `
		SELECT d.day AT TIME ZONE 'UTC', COALESCE(c.sent, 0)::bigint, COALESCE(w.sent, 0)::bigint
		FROM generate_series($1::date::timestamp, $2::date::timestamp, interval '1 day') AS d(day)
		LEFT JOIN (
			SELECT send_date, SUM(emails_sent) AS sent FROM campaign_daily_sends
			WHERE send_date BETWEEN $1::date AND $2::date GROUP BY send_date
		) c ON c.send_date = d.day::date
		LEFT JOIN (
			SELECT date, SUM(emails_sent) AS sent FROM warmup_statistics
			WHERE date BETWEEN $1::date AND $2::date GROUP BY date
		) w ON w.date = d.day::date
		ORDER BY d.day
	`, startDate.UTC().Format(time.DateOnly), endDate.UTC().Format(time.DateOnly))
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	stats := make([]models.DailyEmailStats, 0)
	for rows.Next() {
		var s models.DailyEmailStats
		if err := rows.Scan(&s.Date, &s.CampaignSent, &s.WarmupSent); err != nil {
			return nil, err
		}
		s.TotalSent = s.CampaignSent + s.WarmupSent
		stats = append(stats, s)
	}
	return stats, rows.Err()
}

// GetHourlyEmailStats sums the worker health samples of one UTC day, every hour
// so far included. Samples are kept for a week, so an older day reads as zero.
func (r *adminRepository) GetHourlyEmailStats(ctx context.Context, date time.Time) ([]models.HourlyEmailStats, error) {
	rows, err := r.db.Query(ctx, `
		SELECT extract(hour FROM h.at AT TIME ZONE 'UTC')::int,
		       COALESCE(SUM(s.sends_succeeded), 0)::bigint,
		       COALESCE(SUM(GREATEST(s.sends_attempted - s.sends_succeeded - s.bounces_hard, 0)), 0)::bigint
		FROM generate_series($1::timestamptz, LEAST($1::timestamptz + interval '23 hours', NOW()), interval '1 hour') AS h(at)
		LEFT JOIN worker_health_samples s ON s.observed_at >= h.at AND s.observed_at < h.at + interval '1 hour'
			AND s.sends_attempted > 0
		GROUP BY h.at ORDER BY h.at
	`, date.UTC().Truncate(24*time.Hour))
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	stats := make([]models.HourlyEmailStats, 0, 24)
	for rows.Next() {
		var s models.HourlyEmailStats
		if err := rows.Scan(&s.Hour, &s.TotalSent, &s.TotalFailed); err != nil {
			return nil, err
		}
		stats = append(stats, s)
	}
	return stats, rows.Err()
}

// GetUserGrowthStats counts new accounts for every day from startDate to
// endDate, both included, with the running total at the end of each.
func (r *adminRepository) GetUserGrowthStats(ctx context.Context, startDate, endDate time.Time) ([]models.UserGrowthStats, error) {
	rows, err := r.db.Query(ctx, `
		SELECT d.day AT TIME ZONE 'UTC', COALESCE(u.added, 0)::bigint,
		       ((SELECT COUNT(*) FROM users WHERE created_at < $1::date::timestamp AT TIME ZONE 'UTC')
		        + COALESCE(SUM(u.added) OVER (ORDER BY d.day), 0))::bigint
		FROM generate_series($1::date::timestamp, $2::date::timestamp, interval '1 day') AS d(day)
		LEFT JOIN (
			SELECT date_trunc('day', created_at AT TIME ZONE 'UTC') AS day, COUNT(*) AS added
			FROM users WHERE created_at >= $1::date::timestamp AT TIME ZONE 'UTC'
			GROUP BY 1
		) u ON u.day = d.day
		ORDER BY d.day
	`, startDate.UTC().Format(time.DateOnly), endDate.UTC().Format(time.DateOnly))
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	stats := make([]models.UserGrowthStats, 0)
	for rows.Next() {
		var s models.UserGrowthStats
		if err := rows.Scan(&s.Date, &s.NewUsers, &s.TotalUsers); err != nil {
			return nil, err
		}
		stats = append(stats, s)
	}
	return stats, rows.Err()
}

// GetAnalyticsTrends compares the last days, today left out of the send
// counters because it is not over, with the same number of days before.
func (r *adminRepository) GetAnalyticsTrends(ctx context.Context, days int) (*models.AnalyticsTrends, error) {
	var users, usersBefore, campaigns, campaignsBefore, emails, emailsBefore int64
	err := r.db.QueryRow(ctx, `
		WITH w AS (
			SELECT NOW() - make_interval(days => $1) AS since, NOW() - make_interval(days => 2 * $1) AS before,
			       (NOW() AT TIME ZONE 'UTC')::date AS today
		), sends AS (
			SELECT send_date AS day, emails_sent AS n FROM campaign_daily_sends, w WHERE send_date >= w.today - 2 * $1 AND send_date < w.today
			UNION ALL
			SELECT date, emails_sent FROM warmup_statistics, w WHERE date >= w.today - 2 * $1 AND date < w.today
		)
		SELECT
			(SELECT COUNT(*) FROM users, w WHERE created_at >= w.since),
			(SELECT COUNT(*) FROM users, w WHERE created_at >= w.before AND created_at < w.since),
			(SELECT COUNT(*) FROM campaigns, w WHERE created_at >= w.since AT TIME ZONE 'UTC'),
			(SELECT COUNT(*) FROM campaigns, w WHERE created_at >= w.before AT TIME ZONE 'UTC' AND created_at < w.since AT TIME ZONE 'UTC'),
			(SELECT COALESCE(SUM(n) FILTER (WHERE day >= w.today - $1), 0)::bigint FROM sends, w),
			(SELECT COALESCE(SUM(n) FILTER (WHERE day < w.today - $1), 0)::bigint FROM sends, w)
	`, days).Scan(&users, &usersBefore, &campaigns, &campaignsBefore, &emails, &emailsBefore)
	if err != nil {
		return nil, err
	}
	growth := func(now, before int64) *float64 {
		if before == 0 {
			return nil
		}
		pct := float64(now-before) / float64(before) * 100
		return &pct
	}
	return &models.AnalyticsTrends{
		Days:                   days,
		UsersGrowthPercent:     growth(users, usersBefore),
		EmailsGrowthPercent:    growth(emails, emailsBefore),
		CampaignsGrowthPercent: growth(campaigns, campaignsBefore),
	}, nil
}

// GetUserRateLimits gets a user's API and realtime throughput limits. Mail
// volume is not one of them: that is a per-mailbox budget and a plan entitlement.
func (r *adminRepository) GetUserRateLimits(ctx context.Context, userID uuid.UUID) (*models.AdminUserRateLimits, error) {
	query := `
		SELECT user_id, limit_read_pm, limit_write_pm, limit_bulk_pm, limit_unibox_pm,
			limit_analytics_pm, limit_api_calls_daily, limit_bulk_ops_daily,
			limit_ws_message_pm, limit_ws_join_pm, limit_ws_event_pm, max_connections,
			notes, updated_by, updated_at
		FROM user_rate_limits
		WHERE user_id = $1
	`

	var limits models.AdminUserRateLimits
	err := r.db.QueryRow(ctx, query, userID).Scan(
		&limits.UserID, &limits.LimitReadPM, &limits.LimitWritePM, &limits.LimitBulkPM,
		&limits.LimitUniboxPM, &limits.LimitAnalyticsPM, &limits.LimitAPICallsDaily,
		&limits.LimitBulkOpsDaily, &limits.LimitWSMessagePM, &limits.LimitWSJoinPM,
		&limits.LimitWSEventPM, &limits.MaxConnections,
		&limits.Notes, &limits.UpdatedBy, &limits.UpdatedAt,
	)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &limits, nil
}

// UpdateUserRateLimits patches a user's limits. Every column is NOT NULL, so the
// row is created first: an INSERT with the unset fields as NULL would be refused.
func (r *adminRepository) UpdateUserRateLimits(ctx context.Context, userID, adminID uuid.UUID, update *models.UpdateUserRateLimitsRequest) error {
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)

	if _, err := tx.Exec(ctx, `
		INSERT INTO user_rate_limits (user_id) VALUES ($1)
		ON CONFLICT (user_id) DO NOTHING
	`, userID); err != nil {
		return err
	}

	if _, err := tx.Exec(ctx, `
		UPDATE user_rate_limits SET
			limit_read_pm = COALESCE($2, limit_read_pm),
			limit_write_pm = COALESCE($3, limit_write_pm),
			limit_bulk_pm = COALESCE($4, limit_bulk_pm),
			limit_unibox_pm = COALESCE($5, limit_unibox_pm),
			limit_analytics_pm = COALESCE($6, limit_analytics_pm),
			limit_api_calls_daily = COALESCE($7, limit_api_calls_daily),
			limit_bulk_ops_daily = COALESCE($8, limit_bulk_ops_daily),
			limit_ws_message_pm = COALESCE($9, limit_ws_message_pm),
			limit_ws_join_pm = COALESCE($10, limit_ws_join_pm),
			limit_ws_event_pm = COALESCE($11, limit_ws_event_pm),
			max_connections = COALESCE($12, max_connections),
			notes = COALESCE($13, notes),
			updated_by = $14,
			updated_at = NOW()
		WHERE user_id = $1
	`,
		userID, update.LimitReadPM, update.LimitWritePM, update.LimitBulkPM,
		update.LimitUniboxPM, update.LimitAnalyticsPM, update.LimitAPICallsDaily,
		update.LimitBulkOpsDaily, update.LimitWSMessagePM, update.LimitWSJoinPM,
		update.LimitWSEventPM, update.MaxConnections, update.Notes, adminID,
	); err != nil {
		return err
	}

	return tx.Commit(ctx)
}

// SearchMailboxesForAdmin lists connected mailboxes platform-wide with
// owner + workspace joined. Cursor pagination by ea.id descending —
// admin tables don't sort by anything more interesting most of the
// time and that keeps the query plan trivial.
func (r *adminRepository) SearchMailboxesForAdmin(ctx context.Context, search *models.AdminMailboxSearch) (*models.AdminMailboxesResult, error) {
	limit := search.Limit
	if limit <= 0 || limit > 200 {
		limit = 50
	}

	args := []interface{}{}
	argNum := 1
	where := "WHERE 1=1"
	if search.MailboxID != nil {
		where += " AND ea.id = $" + itoa(argNum)
		args = append(args, search.MailboxID.UUID)
		argNum++
	}

	if search.Query != "" {
		where += ` AND (ea.email ILIKE $` + itoa(argNum) +
			` OR u.email ILIKE $` + itoa(argNum) +
			` OR o.name ILIKE $` + itoa(argNum) + `)`
		args = append(args, "%"+search.Query+"%")
		argNum++
	}
	switch search.Status {
	case "", "active":
		where += " AND ea.status = 'active'"
	case "inactive":
		where += " AND ea.status <> 'active'"
	case "all":
		// no-op
	default:
		where += " AND ea.status = $" + itoa(argNum)
		args = append(args, search.Status)
		argNum++
	}
	if search.Provider != "" {
		where += " AND ea.provider = $" + itoa(argNum)
		args = append(args, search.Provider)
		argNum++
	}
	switch search.Warmup {
	case "on":
		where += " AND ea.warmup IS NOT NULL"
	case "off":
		where += " AND ea.warmup IS NULL"
	}
	if search.CreatedWithin > 0 {
		where += " AND ea.created_at >= NOW() - ($" + itoa(argNum) + "::int * INTERVAL '1 day')"
		args = append(args, search.CreatedWithin)
		argNum++
	}
	if search.OrgID != nil {
		where += " AND ea.organization_id = $" + itoa(argNum)
		args = append(args, search.OrgID.UUID)
		argNum++
	}

	// Local clause helpers in the established argNum/itoa style.
	addInt := func(frag string, v *int) {
		if v != nil {
			where += " AND " + fmt.Sprintf(frag, argNum)
			args = append(args, *v)
			argNum++
		}
	}
	addAfter := func(col string, v *time.Time) {
		if v != nil {
			where += " AND " + col + " >= $" + itoa(argNum)
			args = append(args, *v)
			argNum++
		}
	}
	addBefore := func(col string, v *time.Time) {
		if v != nil {
			where += " AND " + col + " < ($" + itoa(argNum) + "::timestamptz + INTERVAL '1 day')"
			args = append(args, *v)
			argNum++
		}
	}

	// Ownership / placement
	if search.UserID != nil {
		where += " AND ea.user_id = $" + itoa(argNum)
		args = append(args, search.UserID.UUID)
		argNum++
	}
	if search.WorkerID != nil {
		where += " AND ea.worker_id = $" + itoa(argNum)
		args = append(args, search.WorkerID.UUID)
		argNum++
	}

	// Classification
	if search.RiskBand != "" {
		where += " AND ea.risk_band::text = $" + itoa(argNum)
		args = append(args, search.RiskBand)
		argNum++
	}
	switch search.WarmupPoolType {
	case "":
	case string(models.WarmupPoolTop):
		where += " AND ea.warmup_top_admitted_at IS NOT NULL"
	case string(models.WarmupPoolPremium):
		where += " AND ea.warmup_pool_type = 'premium' AND ea.warmup_top_admitted_at IS NULL"
	default:
		where += " AND ea.warmup_pool_type = $" + itoa(argNum)
		args = append(args, search.WarmupPoolType)
		argNum++
	}
	switch search.SyncedStatus {
	case "never":
		where += " AND ea.last_synced_at IS NULL"
	case "stale":
		where += " AND ea.last_synced_at IS NOT NULL AND NOW() - ea.last_synced_at > INTERVAL '24 hours'"
	case "recent":
		where += " AND ea.last_synced_at IS NOT NULL AND NOW() - ea.last_synced_at <= INTERVAL '24 hours'"
	}

	// Flags
	if search.WarmupPaused {
		where += " AND ea.warmup_paused_at IS NOT NULL"
	}
	if search.TrackingDomainVerified {
		where += " AND ea.tracking_domain_verified = TRUE"
	}
	if search.HasTrackingDomain {
		where += " AND ea.tracking_domain IS NOT NULL AND ea.tracking_domain <> ''"
	}
	if search.HasOrganization {
		where += " AND ea.organization_id IS NOT NULL"
	}
	if search.SignatureSync {
		where += " AND ea.signature_sync = TRUE"
	}
	if search.HasOAuth {
		where += " AND EXISTS (SELECT 1 FROM email_accounts_oauth eao WHERE eao.email_account_id = ea.id)"
	}
	if search.HasSMTPImap {
		where += " AND EXISTS (SELECT 1 FROM email_accounts_smtp_imap easi WHERE easi.email_account_id = ea.id)"
	}

	// Numeric ranges
	addInt("ea.campaign_limit >= $%d", search.CampaignLimitMin)
	addInt("ea.campaign_limit <= $%d", search.CampaignLimitMax)
	addInt("ea.min_wait_time >= $%d", search.MinWaitTimeMin)
	addInt("ea.min_wait_time <= $%d", search.MinWaitTimeMax)

	// Date ranges
	addAfter("ea.created_at", search.CreatedAfter)
	addBefore("ea.created_at", search.CreatedBefore)
	addAfter("ea.last_synced_at", search.LastSyncedAfter)
	addBefore("ea.last_synced_at", search.LastSyncedBefore)

	offset := search.Offset

	orderCol := "ea.id"
	switch search.SortBy {
	case "email":
		orderCol = "ea.email"
	case "created_at":
		orderCol = "ea.created_at"
	case "last_synced_at":
		orderCol = "ea.last_synced_at"
	case "campaign_limit":
		orderCol = "ea.campaign_limit"
	}
	orderDir := "DESC"
	if search.SortBy != "" && !search.SortDesc {
		orderDir = "ASC"
	}
	orderBy := "ORDER BY " + orderCol + " " + orderDir
	if orderCol != "ea.id" {
		orderBy += ", ea.id DESC"
	}

	args = append(args, limit+1)
	limitParam := "$" + itoa(argNum)

	query := `
		SELECT ea.id, ea.email, ea.provider::text, ea.status::text,
			ea.user_id, u.email,
			ea.organization_id, o.name,
			ea.worker_id,
			(ea.warmup IS NOT NULL) AS warmup_enabled,
			ea.risk_band::text, CASE WHEN ea.warmup_top_admitted_at IS NOT NULL AND ea.warmup_pool_type::text = 'premium' THEN 'top' ELSE ea.warmup_pool_type::text END,
			ea.campaign_limit, ea.last_synced_at, ea.created_at
		FROM email_accounts ea
		JOIN users u ON u.id = ea.user_id
		LEFT JOIN organizations o ON o.id = ea.organization_id
		` + where + `
		` + orderBy + `
		` + adminLimitOffset(limitParam, offset)

	rows, err := r.db.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	items := []models.AdminMailboxRow{}
	for rows.Next() {
		var m models.AdminMailboxRow
		if err := rows.Scan(
			&m.ID, &m.Email, &m.Provider, &m.Status,
			&m.UserID, &m.OwnerEmail,
			&m.OrganizationID, &m.OrgName,
			&m.WorkerID,
			&m.WarmupEnabled,
			&m.RiskBand, &m.WarmupPoolType,
			&m.CampaignLimit, &m.LastSyncedAt, &m.CreatedAt,
		); err != nil {
			return nil, err
		}
		items = append(items, m)
	}

	result := &models.AdminMailboxesResult{
		Data:       items,
		Pagination: models.Pagination{HasMore: len(items) > limit},
	}
	if len(items) > limit {
		result.Data = items[:limit]
		result.Pagination.NextCursor = adminNextCursor(offset, limit)
	}

	// Total count for the same filter (drop the trailing LIMIT arg).
	countQuery := `
		SELECT COUNT(*) FROM email_accounts ea
		JOIN users u ON u.id = ea.user_id
		LEFT JOIN organizations o ON o.id = ea.organization_id ` + where
	var total int64
	if err := r.db.QueryRow(ctx, countQuery, args[:len(args)-1]...).Scan(&total); err == nil {
		result.Pagination.Total = &total
	}
	return result, nil
}

// Helper functions
func itoa(i int) string {
	return strconv.Itoa(i)
}

func joinStrings(strs []string, sep string) string {
	return strings.Join(strs, sep)
}

// CountSuperAdmins counts users holding the full live admin mask.
func (r *adminRepository) CountSuperAdmins(ctx context.Context) (int, error) {
	var n int
	err := r.db.QueryRow(ctx,
		`SELECT count(*) FROM users WHERE (admin_permissions & $1) = $1`,
		uint32(models.LiveAdminPermissions)).Scan(&n)
	return n, err
}

// MailboxesOnDomains returns up to limit workspace mailboxes whose address is on one of domains (lowercase), outside skip, and how many match in all.
func (r *adminRepository) MailboxesOnDomains(ctx context.Context, domains []string, skip []uuid.UUID, limit int) ([]models.AdminMailboxTarget, int, error) {
	rows, err := r.db.Query(ctx, `
		SELECT id, email, organization_id, status::text, count(*) OVER ()
		FROM email_accounts
		WHERE lower(split_part(email, '@', 2)) = ANY($1) AND organization_id IS NOT NULL
			AND NOT (id = ANY($2::uuid[]))
		ORDER BY organization_id, email
		LIMIT $3`, domains, skip, limit)
	if err != nil {
		return nil, 0, err
	}
	defer rows.Close()
	var out []models.AdminMailboxTarget
	total := 0
	for rows.Next() {
		var t models.AdminMailboxTarget
		if err := rows.Scan(&t.ID, &t.Email, &t.OrganizationID, &t.Status, &total); err != nil {
			return nil, 0, err
		}
		out = append(out, t)
	}
	return out, total, rows.Err()
}

package repository

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/warmbly/warmbly/internal/models"
)

// subscriptionColumns lists the subscriptions columns in the exact order
// scanSubscription's row.Scan binds them. We must NOT use `SELECT *` here:
// free_trial_started_at / free_trial_ends_at were appended to the table by a
// later migration, so the physical column order no longer matches the struct
// order. With `SELECT *`, the trailing NULL free-trial timestamps land in the
// non-nullable created_at/updated_at scan slots and pgx fails with
// "cannot scan NULL into *time.Time", 500-ing every subscription read.
const subscriptionColumns = `id, user_id, organization_id, plan_id, stripe_customer_id, stripe_subscription_id, stripe_price_id, status, current_period_start, current_period_end, cancel_at_period_end, canceled_at, trial_start, trial_end, free_trial_started_at, free_trial_ends_at, is_enterprise, created_at, updated_at, managed_at, managed_by, managed_reason, managed_until, managed_plan_id, keeps_free_warmup, managed_by_agency_id, premium_pool_size, premium_pool_stripe_item_id`

type SubscriptionRepository interface {
	Create(ctx context.Context, sub *models.Subscription) error
	// CreateTrial writes a trial subscription only if it also claims the owner's one free trial, in one statement.
	CreateTrial(ctx context.Context, sub *models.Subscription) (bool, error)
	Update(ctx context.Context, sub *models.Subscription) error
	GetByID(ctx context.Context, id uuid.UUID) (*models.Subscription, error)
	GetByUserID(ctx context.Context, userID uuid.UUID) (*models.Subscription, error)
	GetByOrganizationID(ctx context.Context, orgID uuid.UUID) (*models.Subscription, error)
	GetByStripeCustomerID(ctx context.Context, customerID string) (*models.Subscription, error)
	GetByStripeSubscriptionID(ctx context.Context, subscriptionID string) (*models.Subscription, error)

	// SetManagedPlan / ClearManagedPlan are the operator-granted plan, kept
	// off Update so a Stripe webhook cannot clear a grant as a side effect.
	SetManagedPlan(ctx context.Context, orgID, planID, adminID uuid.UUID, reason string, until *time.Time) error
	ClearManagedPlan(ctx context.Context, orgID uuid.UUID) error

	// LockPremiumPool runs fn holding the workspace's Premium pool lock, which plan
	// changes and Premium pool changes and records all take; record writes the size inside it.
	LockPremiumPool(ctx context.Context, orgID uuid.UUID, fn func(record func(size int, itemID *string) error) error) error

	// With limits - for realtime
	GetWithLimits(ctx context.Context, orgID uuid.UUID) (*models.SubscriptionWithLimits, error)

	// Enterprise
	SetEnterprise(ctx context.Context, orgID uuid.UUID, isEnterprise bool) error

	// ResumeTrialWarmup resumes the mailboxes the trial expiry paused, keeping their ramp where it stopped.
	ResumeTrialWarmup(ctx context.Context, orgID uuid.UUID) error

	// Webhook idempotency
	WebhookEventExists(ctx context.Context, eventID string) (bool, error)
	RecordWebhookEvent(ctx context.Context, event *models.StripeWebhookEvent) error
}

type subscriptionRepository struct {
	db *pgxpool.Pool
	// sessionLocks is set behind a transaction pooler; see UseSessionLocks.
	sessionLocks *pgxpool.Pool
}

func NewSubscriptionRepository(db *pgxpool.Pool) SubscriptionRepository {
	return &subscriptionRepository{db: db}
}

func (r *subscriptionRepository) Create(ctx context.Context, sub *models.Subscription) error {
	query := `
		INSERT INTO subscriptions (
			id, user_id, organization_id, plan_id, stripe_customer_id, stripe_subscription_id,
			stripe_price_id, status, current_period_start, current_period_end,
			cancel_at_period_end, canceled_at, trial_start, trial_end,
			free_trial_started_at, free_trial_ends_at,
			is_enterprise, created_at, updated_at
		) VALUES (
			$1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19
		)
	`

	now := time.Now()
	_, err := r.db.Exec(ctx, query,
		sub.ID, sub.UserID, sub.OrganizationID, sub.PlanID, sub.StripeCustomerID, sub.StripeSubscriptionID,
		sub.StripePriceID, sub.Status, sub.CurrentPeriodStart, sub.CurrentPeriodEnd,
		sub.CancelAtPeriodEnd, sub.CanceledAt, sub.TrialStart, sub.TrialEnd,
		sub.FreeTrialStartedAt, sub.FreeTrialEndsAt,
		sub.IsEnterprise, now, now,
	)
	return err
}

func (r *subscriptionRepository) CreateTrial(ctx context.Context, sub *models.Subscription) (bool, error) {
	// One statement, so the claim and the row commit or fail together.
	const q = `
		WITH claim AS (
			UPDATE users SET free_trial_used = TRUE, updated_at = now()
			WHERE id = $2 AND NOT free_trial_used
			RETURNING id
		)
		INSERT INTO subscriptions (
			id, user_id, organization_id, plan_id, stripe_customer_id, status,
			free_trial_started_at, free_trial_ends_at
		)
		SELECT $1, claim.id, $3, $4, '', $5, $6, $7 FROM claim`
	tag, err := r.db.Exec(ctx, q, sub.ID, sub.UserID, sub.OrganizationID, sub.PlanID, sub.Status,
		sub.FreeTrialStartedAt, sub.FreeTrialEndsAt)
	if err != nil {
		return false, err
	}
	return tag.RowsAffected() == 1, nil
}

func (r *subscriptionRepository) Update(ctx context.Context, sub *models.Subscription) error {
	query := `
		UPDATE subscriptions SET
			organization_id = $2,
			plan_id = $3,
			stripe_customer_id = $4,
			stripe_subscription_id = $5,
			stripe_price_id = $6,
			status = $7,
			current_period_start = $8,
			current_period_end = $9,
			cancel_at_period_end = $10,
			canceled_at = $11,
			trial_start = $12,
			trial_end = $13,
			free_trial_started_at = $14,
			free_trial_ends_at = $15,
			is_enterprise = $16,
			updated_at = $17
		WHERE id = $1
	`

	_, err := r.db.Exec(ctx, query,
		sub.ID, sub.OrganizationID, sub.PlanID, sub.StripeCustomerID, sub.StripeSubscriptionID,
		sub.StripePriceID, sub.Status, sub.CurrentPeriodStart, sub.CurrentPeriodEnd,
		sub.CancelAtPeriodEnd, sub.CanceledAt, sub.TrialStart, sub.TrialEnd,
		sub.FreeTrialStartedAt, sub.FreeTrialEndsAt,
		sub.IsEnterprise, time.Now(),
	)
	return err
}

func (r *subscriptionRepository) GetByID(ctx context.Context, id uuid.UUID) (*models.Subscription, error) {
	return r.scanSubscription(ctx, `SELECT `+subscriptionColumns+` FROM subscriptions WHERE id = $1`, id)
}

func (r *subscriptionRepository) GetByUserID(ctx context.Context, userID uuid.UUID) (*models.Subscription, error) {
	return r.scanSubscription(ctx, `SELECT `+subscriptionColumns+` FROM subscriptions WHERE user_id = $1 LIMIT 1`, userID)
}

func (r *subscriptionRepository) GetByOrganizationID(ctx context.Context, orgID uuid.UUID) (*models.Subscription, error) {
	return r.scanSubscription(ctx, `SELECT `+subscriptionColumns+` FROM subscriptions WHERE organization_id = $1`, orgID)
}

func (r *subscriptionRepository) GetByStripeCustomerID(ctx context.Context, customerID string) (*models.Subscription, error) {
	return r.scanSubscription(ctx, `SELECT `+subscriptionColumns+` FROM subscriptions WHERE stripe_customer_id = $1`, customerID)
}

func (r *subscriptionRepository) GetByStripeSubscriptionID(ctx context.Context, subscriptionID string) (*models.Subscription, error) {
	return r.scanSubscription(ctx, `SELECT `+subscriptionColumns+` FROM subscriptions WHERE stripe_subscription_id = $1`, subscriptionID)
}

func (r *subscriptionRepository) scanSubscription(ctx context.Context, query string, args ...interface{}) (*models.Subscription, error) {
	row := resultDB(ctx, r.db).QueryRow(ctx, query, args...)

	var sub models.Subscription
	err := row.Scan(
		&sub.ID, &sub.UserID, &sub.OrganizationID, &sub.PlanID, &sub.StripeCustomerID, &sub.StripeSubscriptionID,
		&sub.StripePriceID, &sub.Status, &sub.CurrentPeriodStart, &sub.CurrentPeriodEnd,
		&sub.CancelAtPeriodEnd, &sub.CanceledAt, &sub.TrialStart, &sub.TrialEnd,
		&sub.FreeTrialStartedAt, &sub.FreeTrialEndsAt,
		&sub.IsEnterprise, &sub.CreatedAt, &sub.UpdatedAt,
		&sub.ManagedAt, &sub.ManagedBy, &sub.ManagedReason, &sub.ManagedUntil, &sub.ManagedPlanID,
		&sub.KeepsFreeWarmup, &sub.ManagedByAgencyID, &sub.PremiumPoolSize, &sub.PremiumPoolStripeItemID,
	)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &sub, nil
}

func (r *subscriptionRepository) GetWithLimits(ctx context.Context, orgID uuid.UUID) (*models.SubscriptionWithLimits, error) {
	query := `
		SELECT
			s.id, s.user_id, s.organization_id, s.plan_id, s.stripe_customer_id, s.stripe_subscription_id,
			s.stripe_price_id, s.status, s.current_period_start, s.current_period_end,
			s.cancel_at_period_end, s.canceled_at, s.trial_start, s.trial_end,
			s.free_trial_started_at, s.free_trial_ends_at,
			s.is_enterprise, s.created_at, s.updated_at,
			s.managed_at, s.managed_by, s.managed_reason, s.managed_until, s.managed_plan_id,
			COALESCE(url.limit_ws_message_pm, prl.limit_ws_message_pm, 120) as limit_ws_message_pm,
			COALESCE(url.limit_ws_join_pm, prl.limit_ws_join_pm, 30) as limit_ws_join_pm,
			COALESCE(url.limit_ws_event_pm, prl.limit_ws_event_pm, 60) as limit_ws_event_pm,
			COALESCE(url.max_connections, prl.max_connections, 10) as max_connections
		FROM subscriptions s
		LEFT JOIN plan_rate_limits prl ON prl.plan_id = s.plan_id
		LEFT JOIN user_rate_limits url ON url.user_id = s.user_id AND s.is_enterprise = true
		WHERE s.organization_id = $1
	`

	row := r.db.QueryRow(ctx, query, orgID)

	var result models.SubscriptionWithLimits
	var limits models.RealtimeRateLimits

	err := row.Scan(
		&result.ID, &result.UserID, &result.OrganizationID, &result.PlanID, &result.StripeCustomerID, &result.StripeSubscriptionID,
		&result.StripePriceID, &result.Status, &result.CurrentPeriodStart, &result.CurrentPeriodEnd,
		&result.CancelAtPeriodEnd, &result.CanceledAt, &result.TrialStart, &result.TrialEnd,
		&result.FreeTrialStartedAt, &result.FreeTrialEndsAt,
		&result.IsEnterprise, &result.CreatedAt, &result.UpdatedAt,
		&result.ManagedAt, &result.ManagedBy, &result.ManagedReason, &result.ManagedUntil, &result.ManagedPlanID,
		&limits.LimitWSMessagePM, &limits.LimitWSJoinPM, &limits.LimitWSEventPM, &limits.MaxConnections,
	)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}

	result.RateLimits = &limits
	return &result, nil
}

func (r *subscriptionRepository) SetEnterprise(ctx context.Context, orgID uuid.UUID, isEnterprise bool) error {
	query := `UPDATE subscriptions SET is_enterprise = $2, updated_at = $3 WHERE organization_id = $1`
	_, err := r.db.Exec(ctx, query, orgID, isEnterprise, time.Now())
	return err
}

func (r *subscriptionRepository) ResumeTrialWarmup(ctx context.Context, orgID uuid.UUID) error {
	// The expiry stamps the trial end as the pause time, which no manual pause carries.
	const q = `UPDATE email_accounts ea
		SET warmup = ea.warmup + (now() - ea.warmup_paused_at),
		    warmup_held_at = ea.warmup_held_at + (now() - GREATEST(ea.warmup_paused_at, ea.warmup_held_at)), warmup_paused_at = NULL, updated_at = now()
		FROM subscriptions s
		WHERE s.organization_id = $1 AND ea.organization_id = $1
		  AND ea.warmup IS NOT NULL AND ea.warmup_paused_at = s.free_trial_ends_at`
	_, err := r.db.Exec(ctx, q, orgID)
	return err
}

func (r *subscriptionRepository) WebhookEventExists(ctx context.Context, eventID string) (bool, error) {
	var exists bool
	err := r.db.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM stripe_webhook_events WHERE id = $1)`, eventID).Scan(&exists)
	return exists, err
}

func (r *subscriptionRepository) RecordWebhookEvent(ctx context.Context, event *models.StripeWebhookEvent) error {
	query := `INSERT INTO stripe_webhook_events (id, event_type, processed_at) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`
	_, err := r.db.Exec(ctx, query, event.ID, event.EventType, event.ProcessedAt)
	return err
}

// SetManagedPlan records an operator-granted plan. Kept out of Update so a
// routine subscription write, in particular a Stripe webhook, can never clear
// a grant as a side effect.
func (r *subscriptionRepository) SetManagedPlan(ctx context.Context, orgID, planID, adminID uuid.UUID, reason string, until *time.Time) error {
	_, err := r.db.Exec(ctx, `
		UPDATE subscriptions
		SET managed_plan_id = $2,
		    managed_at      = NOW(),
		    managed_by      = $3,
		    managed_reason  = $4,
		    managed_until   = $5,
		    managed_by_agency_id = NULL,
		    updated_at      = NOW()
		WHERE organization_id = $1`,
		orgID, planID, adminID, reason, until)
	return err
}

// ClearManagedPlan revokes a grant. plan_id was never touched by the grant, so
// the workspace is already on whatever it actually pays for and simply stops
// counting as paid, which is where an expired grant leaves it too.
func (r *subscriptionRepository) ClearManagedPlan(ctx context.Context, orgID uuid.UUID) error {
	_, err := r.db.Exec(ctx, `
		UPDATE subscriptions
		SET managed_at      = NULL,
		    managed_by      = NULL,
		    managed_reason  = NULL,
		    managed_until   = NULL,
		    managed_plan_id = NULL,
		    managed_by_agency_id = NULL,
		    updated_at      = NOW()
		WHERE organization_id = $1`, orgID)
	return err
}

// UseSessionLocks holds the Premium pool lock on a direct connection from locks, since fn waits on Stripe and on the pool.
func (r *subscriptionRepository) UseSessionLocks(locks *pgxpool.Pool) { r.sessionLocks = locks }

func (r *subscriptionRepository) LockPremiumPool(ctx context.Context, orgID uuid.UUID, fn func(record func(size int, itemID *string) error) error) error {
	if r.sessionLocks != nil {
		return r.lockPremiumPoolSession(ctx, orgID, fn)
	}
	tx, err := r.db.Begin(ctx)
	if err != nil {
		return err
	}
	defer tx.Rollback(ctx)
	if _, err = tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended('premium_pool:' || $1::text, 0))`, orgID); err != nil {
		return err
	}
	err = fn(func(size int, itemID *string) error {
		return recordPremiumPoolSize(ctx, tx, orgID, size, itemID)
	})
	if err != nil {
		return err
	}
	return tx.Commit(ctx)
}

// lockPremiumPoolSession takes the transaction path's advisory key, so the two exclude each other during a rolling deploy.
func (r *subscriptionRepository) lockPremiumPoolSession(ctx context.Context, orgID uuid.UUID, fn func(record func(size int, itemID *string) error) error) error {
	conn, err := r.sessionLocks.Acquire(ctx)
	if err != nil {
		return err
	}
	if _, err := conn.Exec(ctx, `SELECT pg_advisory_lock(hashtextextended('premium_pool:' || $1::text, 0))`, orgID); err != nil {
		// The session's state is unknown, and closing it drops any lock it took.
		_ = conn.Hijack().Close(context.WithoutCancel(ctx))
		return err
	}
	defer func() {
		unlockCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		var released bool
		if err := conn.QueryRow(unlockCtx, `SELECT pg_advisory_unlock(hashtextextended('premium_pool:' || $1::text, 0))`, orgID).Scan(&released); err != nil || !released {
			_ = conn.Hijack().Close(unlockCtx)
			return
		}
		conn.Release()
	}()
	return fn(func(size int, itemID *string) error {
		// Written on the session that holds the lock, so a lost lock fails the write.
		err := recordPremiumPoolSize(ctx, conn, orgID, size, itemID)
		var refused *pgconn.PgError
		if errors.As(err, &refused) && refused.Code == "42501" {
			// The direct credential may be good for locks only.
			return pgx.BeginFunc(ctx, r.db, func(tx pgx.Tx) error {
				if err := recordPremiumPoolSize(ctx, tx, orgID, size, itemID); err != nil {
					return err
				}
				// The row stays locked until commit, so a lock still held here means any later holder writes after this.
				return conn.Ping(ctx)
			})
		}
		return err
	})
}

func recordPremiumPoolSize(ctx context.Context, db sendResultDB, orgID uuid.UUID, size int, itemID *string) error {
	_, err := db.Exec(ctx, `UPDATE subscriptions SET premium_pool_size = $2, premium_pool_stripe_item_id = $3, updated_at = NOW()
		WHERE organization_id = $1`, orgID, size, itemID)
	return err
}

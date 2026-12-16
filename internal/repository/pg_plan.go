package repository

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/warmbly/warmbly/internal/models"
)

type PlanRepository interface {
	Create(ctx context.Context, plan *models.Plan) error
	Update(ctx context.Context, plan *models.Plan) error
	GetByID(ctx context.Context, id uuid.UUID) (*models.Plan, error)
	GetByStripePriceID(ctx context.Context, priceID string) (*models.Plan, error)
	GetByStripeProductID(ctx context.Context, productID string) (*models.Plan, error)
	List(ctx context.Context, publicOnly bool) ([]*models.Plan, error)

	// Rate limits
	GetRateLimits(ctx context.Context, planID uuid.UUID) (*models.PlanRateLimits, error)
	SetRateLimits(ctx context.Context, limits *models.PlanRateLimits) error
}

type planRepository struct {
	db *pgxpool.Pool
}

func NewPlanRepository(db *pgxpool.Pool) PlanRepository {
	return &planRepository{db: db}
}

func (r *planRepository) Create(ctx context.Context, plan *models.Plan) error {
	query := `
		INSERT INTO plans (
			id, name, max_contacts, daily_emails, ai_generation, account_limit,
			price, price_yearly, discounted_price, duration_id, savings, public,
			stripe_price_id, stripe_price_id_yearly, stripe_product_id, monthly_credits, monthly_allowance_micro, created_at, updated_at
		) VALUES (
			$1, $2, $3, $4, $5, $6, $7, $8, $9,
			(SELECT id FROM durations WHERE title = $10),
			$11, $12, $13, $14, $15, $16, $17, $18, $19
		)
	`

	now := time.Now()
	_, err := r.db.Exec(ctx, query,
		plan.ID, plan.Name, plan.MaxContacts, plan.DailyEmails, plan.AIGeneration, plan.AccountLimit,
		plan.Price, plan.PriceYearly, plan.DiscountedPrice, string(plan.Duration), plan.Savings, plan.Public,
		plan.StripePriceID, plan.StripePriceIDYearly, plan.StripeProductID, models.CreditsFromMicro(plan.Allowance()), plan.Allowance(), now, now,
	)
	return err
}

func (r *planRepository) Update(ctx context.Context, plan *models.Plan) error {
	query := `
		UPDATE plans SET
			name = $2,
			max_contacts = $3,
			daily_emails = $4,
			ai_generation = $5,
			account_limit = $6,
			price = $7,
			price_yearly = $8,
			discounted_price = $9,
			savings = $10,
			public = $11,
			stripe_price_id = $12,
			stripe_price_id_yearly = $13,
			stripe_product_id = $14,
			monthly_credits = $15,
			updated_at = $16,
			monthly_allowance_micro = $17
		WHERE id = $1
	`

	_, err := r.db.Exec(ctx, query,
		plan.ID, plan.Name, plan.MaxContacts, plan.DailyEmails, plan.AIGeneration, plan.AccountLimit,
		plan.Price, plan.PriceYearly, plan.DiscountedPrice, plan.Savings, plan.Public,
		plan.StripePriceID, plan.StripePriceIDYearly, plan.StripeProductID, models.CreditsFromMicro(plan.Allowance()), time.Now(), plan.Allowance(),
	)
	return err
}

func (r *planRepository) GetByID(ctx context.Context, id uuid.UUID) (*models.Plan, error) {
	return r.scanPlan(ctx, `
		SELECT p.id, p.name, p.max_contacts, p.daily_emails, p.ai_generation, p.account_limit,
			   p.price, p.price_yearly, p.discounted_price, d.title, p.savings, p.public,
			   p.stripe_price_id, p.stripe_price_id_yearly, p.stripe_product_id, p.dedicated_workers, p.daily_campaign_limit,
			   p.monthly_allowance_micro, p.referral_reward_percent, p.monthly_send_pool, p.agency_ai_allowance_micro, p.premium_pool_included, p.created_at, p.updated_at
		FROM plans p
		LEFT JOIN durations d ON d.id = p.duration_id
		WHERE p.id = $1
	`, id)
}

func (r *planRepository) GetByStripePriceID(ctx context.Context, priceID string) (*models.Plan, error) {
	return r.scanPlan(ctx, `
		SELECT p.id, p.name, p.max_contacts, p.daily_emails, p.ai_generation, p.account_limit,
			   p.price, p.price_yearly, p.discounted_price, d.title, p.savings, p.public,
			   p.stripe_price_id, p.stripe_price_id_yearly, p.stripe_product_id, p.dedicated_workers, p.daily_campaign_limit,
			   p.monthly_allowance_micro, p.referral_reward_percent, p.monthly_send_pool, p.agency_ai_allowance_micro, p.premium_pool_included, p.created_at, p.updated_at
		FROM plans p
		LEFT JOIN durations d ON d.id = p.duration_id
		WHERE p.stripe_price_id = $1 OR p.stripe_price_id_yearly = $1
	`, priceID)
}

func (r *planRepository) GetByStripeProductID(ctx context.Context, productID string) (*models.Plan, error) {
	return r.scanPlan(ctx, `
		SELECT p.id, p.name, p.max_contacts, p.daily_emails, p.ai_generation, p.account_limit,
			   p.price, p.price_yearly, p.discounted_price, d.title, p.savings, p.public,
			   p.stripe_price_id, p.stripe_price_id_yearly, p.stripe_product_id, p.dedicated_workers, p.daily_campaign_limit,
			   p.monthly_allowance_micro, p.referral_reward_percent, p.monthly_send_pool, p.agency_ai_allowance_micro, p.premium_pool_included, p.created_at, p.updated_at
		FROM plans p
		LEFT JOIN durations d ON d.id = p.duration_id
		WHERE p.stripe_product_id = $1
	`, productID)
}

func (r *planRepository) scanPlan(ctx context.Context, query string, args ...interface{}) (*models.Plan, error) {
	row := r.db.QueryRow(ctx, query, args...)

	var plan models.Plan
	var duration *string
	var allowance models.Micro
	err := row.Scan(
		&plan.ID, &plan.Name, &plan.MaxContacts, &plan.DailyEmails, &plan.AIGeneration, &plan.AccountLimit,
		&plan.Price, &plan.PriceYearly, &plan.DiscountedPrice, &duration, &plan.Savings, &plan.Public,
		&plan.StripePriceID, &plan.StripePriceIDYearly, &plan.StripeProductID, &plan.DedicatedWorkers, &plan.DailyCampaignLimit,
		&allowance, &plan.ReferralRewardPercent, &plan.MonthlySendPool, &plan.AgencyAIAllowance, &plan.PremiumPoolIncluded, &plan.CreatedAt, &plan.UpdatedAt,
	)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}

	if duration != nil {
		plan.Duration = models.Duration(*duration)
	}
	plan.MonthlyAllowanceUSD, plan.MonthlyCredits = allowance.USD(), models.CreditsFromMicro(allowance)
	plan.AgencyAIAllowanceUSD = agencyAIAllowanceUSD(plan.AgencyAIAllowance)
	return &plan, nil
}

func (r *planRepository) List(ctx context.Context, publicOnly bool) ([]*models.Plan, error) {
	query := `
		SELECT p.id, p.name, p.max_contacts, p.daily_emails, p.ai_generation, p.account_limit,
			   p.price, p.price_yearly, p.discounted_price, d.title, p.savings, p.public,
			   p.stripe_price_id, p.stripe_price_id_yearly, p.stripe_product_id, p.dedicated_workers, p.daily_campaign_limit,
			   p.monthly_allowance_micro, p.referral_reward_percent, p.monthly_send_pool, p.agency_ai_allowance_micro, p.premium_pool_included, p.created_at, p.updated_at
		FROM plans p
		LEFT JOIN durations d ON d.id = p.duration_id
	`
	if publicOnly {
		query += " WHERE p.public = true"
	}
	query += " ORDER BY p.price ASC"

	rows, err := r.db.Query(ctx, query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var plans []*models.Plan
	for rows.Next() {
		var plan models.Plan
		var duration *string
		var allowance models.Micro
		err := rows.Scan(
			&plan.ID, &plan.Name, &plan.MaxContacts, &plan.DailyEmails, &plan.AIGeneration, &plan.AccountLimit,
			&plan.Price, &plan.PriceYearly, &plan.DiscountedPrice, &duration, &plan.Savings, &plan.Public,
			&plan.StripePriceID, &plan.StripePriceIDYearly, &plan.StripeProductID, &plan.DedicatedWorkers, &plan.DailyCampaignLimit,
			&allowance, &plan.ReferralRewardPercent, &plan.MonthlySendPool, &plan.AgencyAIAllowance, &plan.PremiumPoolIncluded, &plan.CreatedAt, &plan.UpdatedAt,
		)
		if err != nil {
			return nil, err
		}
		if duration != nil {
			plan.Duration = models.Duration(*duration)
		}
		plan.MonthlyAllowanceUSD, plan.MonthlyCredits = allowance.USD(), models.CreditsFromMicro(allowance)
		plan.AgencyAIAllowanceUSD = agencyAIAllowanceUSD(plan.AgencyAIAllowance)
		plans = append(plans, &plan)
	}
	return plans, nil
}

func (r *planRepository) GetRateLimits(ctx context.Context, planID uuid.UUID) (*models.PlanRateLimits, error) {
	query := `SELECT * FROM plan_rate_limits WHERE plan_id = $1`
	row := r.db.QueryRow(ctx, query, planID)

	var limits models.PlanRateLimits
	err := row.Scan(
		&limits.PlanID,
		&limits.LimitReadPM, &limits.LimitWritePM, &limits.LimitBulkPM,
		&limits.LimitUniboxPM, &limits.LimitAnalyticsPM,
		&limits.LimitAPICallsDaily, &limits.LimitBulkOpsDaily,
		&limits.LimitWSMessagePM, &limits.LimitWSJoinPM, &limits.LimitWSEventPM, &limits.MaxConnections,
		&limits.CreatedAt, &limits.UpdatedAt,
	)
	if err == pgx.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &limits, nil
}

func (r *planRepository) SetRateLimits(ctx context.Context, limits *models.PlanRateLimits) error {
	query := `
		INSERT INTO plan_rate_limits (
			plan_id, limit_read_pm, limit_write_pm, limit_bulk_pm,
			limit_unibox_pm, limit_analytics_pm, limit_api_calls_daily, limit_bulk_ops_daily,
			limit_ws_message_pm, limit_ws_join_pm, limit_ws_event_pm, max_connections,
			created_at, updated_at
		) VALUES (
			$1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14
		)
		ON CONFLICT (plan_id) DO UPDATE SET
			limit_read_pm = EXCLUDED.limit_read_pm,
			limit_write_pm = EXCLUDED.limit_write_pm,
			limit_bulk_pm = EXCLUDED.limit_bulk_pm,
			limit_unibox_pm = EXCLUDED.limit_unibox_pm,
			limit_analytics_pm = EXCLUDED.limit_analytics_pm,
			limit_api_calls_daily = EXCLUDED.limit_api_calls_daily,
			limit_bulk_ops_daily = EXCLUDED.limit_bulk_ops_daily,
			limit_ws_message_pm = EXCLUDED.limit_ws_message_pm,
			limit_ws_join_pm = EXCLUDED.limit_ws_join_pm,
			limit_ws_event_pm = EXCLUDED.limit_ws_event_pm,
			max_connections = EXCLUDED.max_connections,
			updated_at = EXCLUDED.updated_at
	`

	now := time.Now()
	_, err := r.db.Exec(ctx, query,
		limits.PlanID,
		limits.LimitReadPM, limits.LimitWritePM, limits.LimitBulkPM,
		limits.LimitUniboxPM, limits.LimitAnalyticsPM, limits.LimitAPICallsDaily, limits.LimitBulkOpsDaily,
		limits.LimitWSMessagePM, limits.LimitWSJoinPM, limits.LimitWSEventPM, limits.MaxConnections,
		now, now,
	)
	return err
}

func agencyAIAllowanceUSD(m *models.Micro) *float64 {
	if m == nil {
		return nil
	}
	v := m.USD()
	return &v
}

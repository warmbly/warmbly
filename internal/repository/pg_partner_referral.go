package repository

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/warmbly/warmbly/internal/models"
)

type PartnerReferralRepository struct{ db *pgxpool.Pool }

func NewPartnerReferralRepository(db *pgxpool.Pool) *PartnerReferralRepository {
	return &PartnerReferralRepository{db: db}
}

func (r *PartnerReferralRepository) GetPartnerReferral(ctx context.Context, orgID uuid.UUID) (*models.PartnerReferral, error) {
	ref := &models.PartnerReferral{OrganizationID: orgID}
	err := r.db.QueryRow(ctx, `
		SELECT click_id, COALESCE(customer_id,''), created_at
		FROM organization_tolt_referrals WHERE active_organization_id = $1`, orgID).Scan(&ref.ClickID, &ref.CustomerID, &ref.CreatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return ref, nil
}

func (r *PartnerReferralRepository) MarkPartnerLeadReported(ctx context.Context, orgID uuid.UUID, customerID string) error {
	_, err := r.db.Exec(ctx, `
		UPDATE organization_tolt_referrals SET customer_id = $2
		WHERE organization_id = $1 AND customer_id IS NULL`, orgID, customerID)
	return err
}

func (r *PartnerReferralRepository) ClaimPartnerLead(ctx context.Context, orgID uuid.UUID, clickID string) (bool, error) {
	result, err := r.db.Exec(ctx, `
		UPDATE organization_tolt_referrals SET lead_attempted_at = now()
		WHERE organization_id = $1 AND click_id = $2 AND customer_id IS NULL AND active_organization_id IS NOT NULL AND signup_user_id IS NOT NULL
		  AND (lead_attempted_at IS NULL OR lead_attempted_at < now() - interval '5 minutes')`, orgID, clickID)
	return result.RowsAffected() == 1, err
}

func (r *PartnerReferralRepository) ListUnreportedPartnerReferrals(ctx context.Context, after, before time.Time, limit int) ([]models.PartnerReferral, error) {
	rows, err := r.db.Query(ctx, `
		SELECT r.organization_id, r.click_id, r.created_at, u.email, trim(concat_ws(' ', u.first_name, u.last_name))
		FROM organization_tolt_referrals r JOIN users u ON u.id = r.signup_user_id
		WHERE r.customer_id IS NULL AND r.active_organization_id IS NOT NULL AND r.identity_erased_at IS NULL AND r.created_at < $2
		  AND (r.created_at >= $1 OR EXISTS (
		      SELECT 1 FROM organization_tolt_payments p
		      WHERE p.organization_id = r.organization_id AND p.amount_cents > 0 AND NOT p.refunded))
		  AND (lead_attempted_at IS NULL OR lead_attempted_at < $2)
		ORDER BY lead_attempted_at NULLS FIRST, r.created_at LIMIT $3`, after, before, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (models.PartnerReferral, error) {
		var ref models.PartnerReferral
		err := row.Scan(&ref.OrganizationID, &ref.ClickID, &ref.CreatedAt, &ref.OwnerEmail, &ref.OwnerName)
		return ref, err
	})
}

func (r *PartnerReferralRepository) RecordPartnerPayment(ctx context.Context, p models.PartnerPayment) error {
	_, err := r.db.Exec(ctx, `
		INSERT INTO organization_tolt_payments
		(organization_id, invoice_id, amount_cents, billing_interval, paid_at, credits_checked)
		VALUES ($1, $2, $3, $4, $5, true)
		ON CONFLICT (organization_id, invoice_id) DO UPDATE SET
		    amount_cents = EXCLUDED.amount_cents, billing_interval = EXCLUDED.billing_interval,
		    paid_at = EXCLUDED.paid_at, credits_checked = true
		WHERE NOT organization_tolt_payments.credits_checked AND NOT organization_tolt_payments.refunded
		  AND organization_tolt_payments.attempted_at IS NULL AND organization_tolt_payments.transaction_id IS NULL`,
		p.OrganizationID, p.InvoiceID, p.AmountCents, p.Interval, p.PaidAt)
	return err
}

func (r *PartnerReferralRepository) RefundPartnerPayment(ctx context.Context, orgID uuid.UUID, invoiceID string) error {
	if orgID == uuid.Nil {
		// After deletion only a signed refund for an existing, detached invoice can match.
		_, err := r.db.Exec(ctx, `
			UPDATE organization_tolt_payments p SET refunded = true,
				amount_cents = CASE WHEN p.attempted_at IS NULL AND p.transaction_id IS NULL THEN 0 ELSE p.amount_cents END
			FROM organization_tolt_referrals r WHERE p.organization_id = r.organization_id
			  AND r.active_organization_id IS NULL AND p.invoice_id = $1`, invoiceID)
		return err
	}
	// The subscription lookup can precede deletion. The original billing key survives it.
	_, err := r.db.Exec(ctx, `
		INSERT INTO organization_tolt_payments
		(organization_id, invoice_id, amount_cents, refunded)
		SELECT organization_id, $2, 0, true FROM organization_tolt_referrals WHERE organization_id = $1
		ON CONFLICT (organization_id, invoice_id) DO UPDATE SET refunded = true,
		    amount_cents = CASE WHEN organization_tolt_payments.attempted_at IS NULL
		        AND organization_tolt_payments.transaction_id IS NULL THEN 0
		        ELSE organization_tolt_payments.amount_cents END`, orgID, invoiceID)
	return err
}

// Claim a short lease so replicas can drain the queue without holding locks during HTTP calls.
func (r *PartnerReferralRepository) ClaimPartnerPayments(ctx context.Context, limit int) ([]models.PartnerPayment, error) {
	rows, err := r.db.Query(ctx, `
		WITH pending AS (
			SELECT p.organization_id, p.invoice_id, r.customer_id FROM organization_tolt_payments p
			JOIN organization_tolt_referrals r USING (organization_id)
			WHERE r.customer_id IS NOT NULL AND p.amount_cents > 0
			  AND ((p.transaction_id IS NULL AND p.credits_checked)
			       OR (p.transaction_id IS NOT NULL AND p.refunded AND NOT p.refund_reported)
			       OR (p.transaction_id IS NOT NULL AND NOT p.refunded AND p.decline_by > now()))
			  AND (p.attempted_at IS NULL OR p.attempted_at < now() - interval '5 minutes')
			ORDER BY p.attempted_at NULLS FIRST, p.paid_at LIMIT $1 FOR UPDATE OF p SKIP LOCKED
		)
		UPDATE organization_tolt_payments p SET attempted_at = now() FROM pending q
		WHERE p.organization_id = q.organization_id AND p.invoice_id = q.invoice_id
		RETURNING p.organization_id, p.invoice_id, p.amount_cents, p.billing_interval, p.paid_at,
		q.customer_id, COALESCE(p.transaction_id,''), p.refunded, COALESCE(p.decline_reason,''), p.decline_by IS NOT NULL`, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[models.PartnerPayment])
}

// A pending decline keeps its lease, so it retries every five minutes for a day after the payment is reported.
func (r *PartnerReferralRepository) MarkPartnerPaymentReported(ctx context.Context, p models.PartnerPayment) error {
	_, err := r.db.Exec(ctx, `
		UPDATE organization_tolt_payments SET transaction_id = $3, refund_reported = $4,
		    attempted_at = CASE WHEN decline_by IS NULL THEN NULL ELSE attempted_at END,
		    decline_by = CASE WHEN transaction_id IS NULL AND decline_by IS NOT NULL THEN now() + interval '1 day' ELSE decline_by END
		WHERE organization_id = $1 AND invoice_id = $2`, p.OrganizationID, p.InvoiceID, p.TransactionID, p.Refunded)
	return err
}

// MatchPartnerAccount compares the workspace owner with the affiliate, ignoring plus-tags, and lists the Stripe customers the affiliate owns.
func (r *PartnerReferralRepository) MatchPartnerAccount(ctx context.Context, orgID uuid.UUID, partnerEmail string) (bool, []string, error) {
	var sameEmail bool
	var customers []string
	err := r.db.QueryRow(ctx, `
		WITH address AS (SELECT lower(trim($2)) AS email, regexp_replace(lower(trim($2)), '\+[^@]*@', '@') AS untagged),
		partner AS (SELECT u.id FROM users u JOIN address a ON u.email IN (a.email, a.untagged))
		SELECT EXISTS (
			SELECT 1 FROM organizations o JOIN users u ON u.id = o.owner_user_id, address a
			WHERE o.id = $1 AND regexp_replace(lower(u.email), '\+[^@]*@', '@') = a.untagged
		),
		ARRAY(
			SELECT s.stripe_customer_id::text FROM subscriptions s JOIN organizations o ON o.id = s.organization_id
			WHERE o.owner_user_id IN (SELECT id FROM partner) AND s.stripe_customer_id LIKE 'cus\_%'
			UNION
			SELECT a.stripe_customer_id FROM agencies a
			WHERE a.owner_user_id IN (SELECT id FROM partner) AND a.stripe_customer_id LIKE 'cus\_%'
		)`, orgID, partnerEmail).Scan(&sameEmail, &customers)
	return sameEmail, customers, err
}

// SelfReferralTransactions lists payments whose commission was declined because the payer looked like the affiliate.
func (r *PartnerReferralRepository) SelfReferralTransactions(ctx context.Context, orgID uuid.UUID) ([]string, error) {
	rows, err := r.db.Query(ctx, `
		SELECT transaction_id FROM organization_tolt_payments
		WHERE organization_id = $1 AND transaction_id IS NOT NULL AND decline_by IS NULL AND decline_reason <> 'dispute'`, orgID)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowTo[string])
}

func (r *PartnerReferralRepository) DeclinePartnerPayment(ctx context.Context, p models.PartnerPayment) error {
	_, err := r.db.Exec(ctx, `
		UPDATE organization_tolt_payments SET decline_reason = $3, decline_by = now() + interval '1 day'
		WHERE organization_id = $1 AND invoice_id = $2 AND decline_reason IS NULL`, p.OrganizationID, p.InvoiceID, p.DeclineReason)
	return err
}

func (r *PartnerReferralRepository) FinishPartnerDecline(ctx context.Context, p models.PartnerPayment) error {
	_, err := r.db.Exec(ctx, `
		UPDATE organization_tolt_payments SET decline_by = NULL
		WHERE organization_id = $1 AND invoice_id = $2 AND decline_reason = $3`, p.OrganizationID, p.InvoiceID, p.DeclineReason)
	return err
}

// HoldPartnerPayment takes an invoice id from a signed Stripe event. Like a refund, it outlives the workspace.
func (r *PartnerReferralRepository) HoldPartnerPayment(ctx context.Context, invoiceID string) error {
	_, err := r.db.Exec(ctx, `
		UPDATE organization_tolt_payments SET decline_reason = 'dispute', decline_by = now() + interval '1 day'
		WHERE invoice_id = $1 AND NOT refunded AND decline_reason IS DISTINCT FROM 'dispute'`, invoiceID)
	return err
}

func (r *PartnerReferralRepository) PartnerPaymentHeld(ctx context.Context, invoiceID string) (bool, error) {
	var held bool
	err := r.db.QueryRow(ctx, `
		SELECT EXISTS (SELECT 1 FROM organization_tolt_payments
		WHERE invoice_id = $1 AND NOT refunded AND decline_reason = 'dispute')`, invoiceID).Scan(&held)
	return held, err
}

func (r *PartnerReferralRepository) ClaimPartnerErasures(ctx context.Context, limit int) ([]models.PartnerErasure, error) {
	rows, err := r.db.Query(ctx, `
		WITH pending AS (
			SELECT organization_id FROM organization_tolt_referrals
			WHERE (active_organization_id IS NULL OR signup_user_id IS NULL) AND identity_erased_at IS NULL
			  AND (lead_attempted_at IS NULL OR lead_attempted_at < now() - interval '5 minutes')
			ORDER BY lead_attempted_at NULLS FIRST LIMIT $1 FOR UPDATE SKIP LOCKED
		)
		UPDATE organization_tolt_referrals r SET lead_attempted_at = now() FROM pending q
		WHERE r.organization_id = q.organization_id
		RETURNING r.organization_id, COALESCE(r.customer_id,''), r.click_id,
			r.active_organization_id IS NOT NULL OR EXISTS (
				SELECT 1 FROM organization_tolt_payments p
				WHERE p.organization_id = r.organization_id AND p.amount_cents > 0 AND NOT p.refunded
			)`, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, pgx.RowToStructByPos[models.PartnerErasure])
}

func (r *PartnerReferralRepository) FinishPartnerErasure(ctx context.Context, externalID uuid.UUID, customerID string) error {
	_, err := r.db.Exec(ctx, `
		UPDATE organization_tolt_referrals
		SET click_id = 'erased', identity_erased_at = now(), signup_user_id = NULL, customer_id = COALESCE(customer_id, NULLIF($2,''))
		WHERE organization_id = $1 AND (active_organization_id IS NULL OR signup_user_id IS NULL)
		  AND (customer_id IS NULL OR customer_id = $2)`, externalID, customerID)
	return err
}

func (r *PartnerReferralRepository) ClaimLegacyReferrals(ctx context.Context, limit int) ([]models.PartnerReferral, error) {
	rows, err := r.db.Query(ctx, `
		WITH pending AS (
			SELECT organization_id FROM organization_partner_referrals
			WHERE lead_reported_at IS NULL AND created_at >= now() - interval '7 days'
			  AND (lead_attempted_at IS NULL OR lead_attempted_at < now() - interval '10 minutes')
			ORDER BY lead_attempted_at NULLS FIRST, created_at LIMIT $1 FOR UPDATE SKIP LOCKED
		)
		UPDATE organization_partner_referrals r SET lead_attempted_at = now() FROM pending q
		WHERE r.organization_id = q.organization_id
		RETURNING r.organization_id, r.dub_click_id`, limit)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (models.PartnerReferral, error) {
		var ref models.PartnerReferral
		err := row.Scan(&ref.OrganizationID, &ref.ClickID)
		return ref, err
	})
}

func (r *PartnerReferralRepository) MarkLegacyReferralReported(ctx context.Context, orgID uuid.UUID) error {
	_, err := r.db.Exec(ctx, `
		UPDATE organization_partner_referrals SET lead_reported_at = now()
		WHERE organization_id = $1 AND lead_reported_at IS NULL`, orgID)
	return err
}

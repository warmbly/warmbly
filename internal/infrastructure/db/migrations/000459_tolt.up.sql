-- The previous release keeps its own referral table and retry queue.
CREATE TABLE public.organization_tolt_referrals (
    organization_id uuid PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
    signup_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL,
    click_id text NOT NULL CHECK (char_length(click_id) BETWEEN 5 AND 64),
    customer_id text UNIQUE,
    lead_attempted_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX organization_tolt_pending_leads ON public.organization_tolt_referrals
    (lead_attempted_at NULLS FIRST, created_at) WHERE customer_id IS NULL;

-- A refund can arrive before invoice.paid. A zero amount preserves that reversal.
CREATE TABLE public.organization_tolt_payments (
    organization_id uuid NOT NULL REFERENCES public.organization_tolt_referrals(organization_id) ON DELETE CASCADE,
    invoice_id text NOT NULL,
    amount_cents bigint NOT NULL CHECK (amount_cents >= 0),
    billing_interval text CHECK (billing_interval IN ('month', 'year')),
    paid_at timestamptz,
    transaction_id text UNIQUE,
    refunded boolean NOT NULL DEFAULT false,
    refund_reported boolean NOT NULL DEFAULT false,
    attempted_at timestamptz,
    PRIMARY KEY (organization_id, invoice_id),
    CHECK (amount_cents > 0 AND billing_interval IS NOT NULL AND paid_at IS NOT NULL OR refunded)
);

CREATE INDEX organization_tolt_pending_payments ON public.organization_tolt_payments
    (attempted_at NULLS FIRST, paid_at)
    WHERE amount_cents > 0 AND (transaction_id IS NULL OR (refunded AND NOT refund_reported));

SET LOCAL lock_timeout = '10s';

ALTER TABLE public.plans
    ADD COLUMN social_accounts_included integer NOT NULL DEFAULT 0
    CONSTRAINT plans_social_accounts_included_check CHECK (social_accounts_included >= 0);

UPDATE public.plans SET social_accounts_included = 5
WHERE monthly_send_pool IS NULL
  AND (id = '00000000-0000-0000-0000-000000000130'
       OR lower(btrim(coalesce(name, ''))) = 'business'
       OR (premium_pool_included = 250 AND lower(btrim(coalesce(name, ''))) LIKE 'business %'));

UPDATE public.plans SET social_accounts_included = 1
WHERE monthly_send_pool IS NULL AND social_accounts_included = 0
  AND (id IN ('00000000-0000-0000-0000-000000000120', '00000000-0000-0000-0000-000000000121')
       OR lower(btrim(coalesce(name, ''))) LIKE 'grow%');

-- An Enterprise workspace has its own rate and no included accounts, unless an agency pays for it.
CREATE FUNCTION public.social_account_allowance(org uuid)
RETURNS TABLE(plan_id uuid, enterprise boolean, accounts integer) LANGUAGE sql STABLE AS $$
    SELECT p.id, s.enterprise,
           CASE WHEN NOT s.enterprise
                     AND (s.granted OR (s.stripe_subscription_id IS NOT NULL AND s.status IN ('active', 'trialing')))
                     AND p.monthly_send_pool IS NULL
                THEN p.social_accounts_included ELSE 0 END
    FROM (
        SELECT plan_id, managed_plan_id, stripe_subscription_id, status,
               is_enterprise AND managed_by_agency_id IS NULL AS enterprise,
               managed_at IS NOT NULL AND (managed_until IS NULL OR managed_until > statement_timestamp()) AS granted
        FROM public.subscriptions WHERE organization_id = org
    ) s
    JOIN public.plans p ON p.id = CASE WHEN s.granted THEN s.managed_plan_id ELSE s.plan_id END
$$;

-- The previous release reads this signature, so it stays until the rollback window closes.
CREATE OR REPLACE FUNCTION public.social_billing_plan(org uuid)
RETURNS TABLE(plan_id uuid, includes_account boolean) LANGUAGE sql STABLE AS $$
    SELECT a.plan_id, a.accounts > 0 FROM public.social_account_allowance(org) a
$$;

-- The longest-connected billed accounts, up to the plan's allowance. A NULL limit would mean no limit.
CREATE FUNCTION public.included_social_seats(org uuid)
RETURNS TABLE(id uuid) LANGUAGE sql STABLE AS $$
    SELECT a.id
    FROM public.social_accounts a
    WHERE a.organization_id = org AND a.billing_mode = 'store' AND a.removed_at IS NULL AND a.paid_through IS NOT NULL
    ORDER BY coalesce(a.connected_at, a.created_at), a.created_at, a.id
    LIMIT coalesce((SELECT accounts FROM public.social_account_allowance(org)), 0)
$$;

-- Volatile, so the allowance is read after any wait for a subscription update.
CREATE FUNCTION public.social_seat_included(org uuid, seat uuid) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    RETURN public.lock_social_allowance(org)
        AND EXISTS (SELECT 1 FROM public.included_social_seats(org) i WHERE i.id = seat);
END
$$;

CREATE OR REPLACE FUNCTION public.cover_social_renewal() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    -- A committed removal may already have reached GraphKit, including during a rollback.
    IF OLD.unpaid_removal_at IS NOT NULL THEN
        RETURN NULL;
    END IF;
    IF NOT public.social_seat_included(OLD.organization_id, OLD.id) THEN
        -- During the retry cooldown the caller supplies no authorized price.
        IF NEW.pending_charge_micros IS NULL THEN
            RETURN NULL;
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.paid_key IS NOT NULL AND OLD.paid_micros > 0 THEN
        IF OLD.paid_through - interval '1 month' > statement_timestamp() THEN
            RETURN NULL;
        END IF;
        NEW.prior_paid_key := OLD.paid_key;
        NEW.prior_paid_micros := OLD.paid_micros;
        NEW.prior_paid_through := OLD.paid_through;
    END IF;
    NEW.pending_charge_key := NULL;
    NEW.pending_charge_micros := 0;
    NEW.pending_reserved_at := NULL;
    NEW.billing_attempted_at := OLD.billing_attempted_at;
    NEW.monthly_retail_micros := 0;
    NEW.paid_through := OLD.paid_through + interval '1 month';
    NEW.included_through := NEW.paid_through;
    NEW.paid_key := NULL;
    NEW.paid_micros := 0;
    NEW.billing_failures := 0;
    NEW.unpaid_since := NULL;
    NEW.last_notice := '';
    RETURN NEW;
END
$$;

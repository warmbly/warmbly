SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.social_billing_plan(org uuid)
RETURNS TABLE(plan_id uuid, includes_account boolean) LANGUAGE sql STABLE AS $$
    SELECT p.id,
           (s.granted OR (s.stripe_subscription_id IS NOT NULL AND s.status IN ('active', 'trialing')))
           AND p.monthly_send_pool IS NULL
           AND (p.id = '00000000-0000-0000-0000-000000000130'
                OR lower(btrim(coalesce(p.name, ''))) = 'business'
                OR (p.premium_pool_included = 250 AND lower(btrim(coalesce(p.name, ''))) LIKE 'business %'))
    FROM (
        SELECT plan_id, managed_plan_id, stripe_subscription_id, status,
               managed_at IS NOT NULL AND (managed_until IS NULL OR managed_until > statement_timestamp()) AS granted
        FROM public.subscriptions WHERE organization_id = org
    ) s
    JOIN public.plans p ON p.id = CASE WHEN s.granted THEN s.managed_plan_id ELSE s.plan_id END
$$;

CREATE OR REPLACE FUNCTION public.cover_social_renewal() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    -- A committed removal may already have reached GraphKit, including during a rollback.
    IF OLD.unpaid_removal_at IS NOT NULL THEN
        RETURN NULL;
    END IF;
    IF NOT public.lock_social_allowance(OLD.organization_id)
       OR OLD.id IS DISTINCT FROM (SELECT id FROM public.first_social_seat(OLD.organization_id)) THEN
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

DROP FUNCTION public.social_seat_included(uuid, uuid);
DROP FUNCTION public.included_social_seats(uuid);
DROP FUNCTION public.social_account_allowance(uuid);
ALTER TABLE public.plans DROP COLUMN social_accounts_included;

-- Quotes and both versions of the billing worker use the same effective subscription and Business variants.
CREATE FUNCTION public.social_billing_plan(org uuid)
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

CREATE FUNCTION public.first_social_seat(org uuid)
RETURNS TABLE(id uuid, started timestamptz) LANGUAGE sql STABLE AS $$
    SELECT a.id, coalesce(a.connected_at, a.created_at) AS started
    FROM public.social_accounts a
    WHERE a.organization_id = org AND a.billing_mode = 'store' AND a.removed_at IS NULL AND a.paid_through IS NOT NULL
    ORDER BY started, a.created_at, a.id LIMIT 1
$$;

-- A plan change and a reservation take effect in lock order, even after waiting for a subscription update.
CREATE FUNCTION public.lock_social_allowance(org uuid) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    PERFORM 1 FROM public.subscriptions WHERE organization_id = org FOR SHARE;
    RETURN EXISTS (SELECT 1 FROM public.social_billing_plan(org) WHERE includes_account);
END
$$;

-- Intercept the shared reservation write before a charge key can reach either version's payment batch.
CREATE FUNCTION public.cover_social_renewal() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT public.lock_social_allowance(OLD.organization_id)
       OR OLD.id IS DISTINCT FROM (SELECT id FROM public.first_social_seat(OLD.organization_id)) THEN
        RETURN NEW;
    END IF;
    -- Preserve the charge reference until a prepaid month is no longer refundable on removal.
    IF OLD.paid_key IS NOT NULL AND OLD.paid_micros > 0 AND OLD.paid_through - interval '1 month' > statement_timestamp() THEN
        RETURN NULL;
    END IF;
    NEW.pending_charge_key := NULL;
    NEW.pending_charge_micros := 0;
    NEW.pending_reserved_at := NULL;
    NEW.billing_attempted_at := OLD.billing_attempted_at;
    NEW.monthly_retail_micros := 0;
    NEW.paid_through := OLD.paid_through + interval '1 month';
    NEW.paid_key := NULL;
    NEW.paid_micros := 0;
    NEW.billing_failures := 0;
    NEW.unpaid_since := NULL;
    NEW.last_notice := '';
    RETURN NEW;
END
$$;

CREATE TRIGGER cover_social_renewal BEFORE UPDATE OF pending_charge_key ON public.social_accounts
    FOR EACH ROW WHEN (OLD.pending_charge_key IS NULL AND NEW.pending_charge_key IS NOT NULL
        AND OLD.billing_mode = 'store' AND OLD.removed_at IS NULL AND OLD.paid_through IS NOT NULL)
    EXECUTE FUNCTION public.cover_social_renewal();

CREATE FUNCTION public.guard_social_connection() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    -- Older servers must abandon a priced first connection before collecting money.
    IF TG_OP = 'INSERT' AND NEW.charged_micros > 0 AND public.lock_social_allowance(NEW.organization_id)
       AND NOT EXISTS (SELECT 1 FROM public.first_social_seat(NEW.organization_id)) THEN
        RAISE EXCEPTION 'Check the social account price again'
            USING ERRCODE = '23514', CONSTRAINT = 'social_first_account_included';
    END IF;
    -- Both reconcilers retry an open sign-in until the account and its first month are recorded.
    IF NEW.status = 'succeeded' AND NEW.charged_micros = 0 THEN
        NEW.status := 'sign_in';
    END IF;
    RETURN NEW;
END
$$;

CREATE TRIGGER guard_social_connection BEFORE INSERT OR UPDATE OF status ON public.social_connect_sessions
    FOR EACH ROW WHEN (NEW.kind = 'connect' AND NEW.account_id IS NULL)
    EXECUTE FUNCTION public.guard_social_connection();

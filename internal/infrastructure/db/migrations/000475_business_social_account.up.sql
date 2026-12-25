SET LOCAL lock_timeout = '10s';

-- A removal can be dated before a prepaid month even if it acquires the row after a covered renewal.
ALTER TABLE public.social_accounts
    ADD COLUMN prior_paid_key text,
    ADD COLUMN prior_paid_micros bigint,
    ADD COLUMN prior_paid_through timestamptz,
    ADD COLUMN included_through timestamptz,
    ADD COLUMN unpaid_removal_at timestamptz;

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

CREATE TRIGGER cover_social_renewal BEFORE UPDATE OF pending_charge_key ON public.social_accounts
    FOR EACH ROW WHEN (OLD.pending_charge_key IS NULL AND NEW.pending_charge_key IS NOT NULL
        AND OLD.billing_mode = 'store' AND OLD.removed_at IS NULL AND OLD.paid_through IS NOT NULL)
    EXECUTE FUNCTION public.cover_social_renewal();

-- Both releases refund from the original paid fields, including on a later reconciliation pass.
CREATE FUNCTION public.resolve_social_prepayment() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.removed_at < OLD.prior_paid_through - interval '1 month' AND NEW.paid_key IS NULL THEN
        NEW.paid_key := OLD.prior_paid_key;
        NEW.paid_micros := OLD.prior_paid_micros;
        NEW.monthly_retail_micros := OLD.prior_paid_micros;
        NEW.paid_through := OLD.prior_paid_through;
        NEW.included_through := NULL;
    END IF;
    NEW.prior_paid_key := NULL;
    NEW.prior_paid_micros := NULL;
    NEW.prior_paid_through := NULL;
    RETURN NEW;
END
$$;

CREATE TRIGGER resolve_social_prepayment BEFORE UPDATE OF removed_at, paid_key ON public.social_accounts
    FOR EACH ROW WHEN (OLD.prior_paid_key IS NOT NULL AND (NEW.removed_at IS NOT NULL OR NEW.paid_key IS NOT NULL))
    EXECUTE FUNCTION public.resolve_social_prepayment();

-- A reactivation starts fresh unless the workspace already paid for the remaining time.
CREATE FUNCTION public.reset_social_period() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.removed_at IS NOT NULL AND NEW.removed_at IS NULL THEN
        IF OLD.pending_charge_key IS NOT NULL THEN
            RAISE EXCEPTION 'A prior social renewal is still settling. Try again after settlement.' USING ERRCODE = '55P03';
        END IF;
        NEW.unpaid_removal_at := NULL;
        -- A failed paid renewal changes the quoted rate without buying a new month.
        IF OLD.paid_through <= OLD.included_through AND OLD.paid_key IS NULL AND OLD.paid_micros = 0 THEN
            NEW.paid_through := NULL;
            NEW.deferred_paid_through := NULL;
        END IF;
        NEW.included_through := NULL;
    ELSIF NEW.paid_through IS NOT NULL AND (OLD.paid_through IS NULL OR NEW.paid_through > OLD.paid_through)
          AND NEW.paid_key IS NULL AND NEW.paid_micros = 0 THEN
        -- The previous release writes the retail rate even when a new connection cost nothing.
        NEW.included_through := NEW.paid_through;
        NEW.monthly_retail_micros := 0;
    END IF;
    RETURN NEW;
END
$$;

CREATE TRIGGER reset_social_period BEFORE UPDATE OF removed_at, paid_through ON public.social_accounts
    FOR EACH ROW WHEN (OLD.billing_mode = 'store' AND
        (OLD.removed_at IS DISTINCT FROM NEW.removed_at OR OLD.paid_through IS DISTINCT FROM NEW.paid_through))
    EXECUTE FUNCTION public.reset_social_period();

CREATE FUNCTION public.guard_social_connection() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    -- Older servers must abandon a priced first connection before collecting money.
    IF TG_OP = 'INSERT' AND NEW.charged_micros > 0 AND public.lock_social_allowance(NEW.organization_id)
       AND NOT EXISTS (SELECT 1 FROM public.first_social_seat(NEW.organization_id)) THEN
        RAISE EXCEPTION 'Check the social account price again'
            USING ERRCODE = '23514', CONSTRAINT = 'social_first_account_included';
    END IF;
    -- A provider may expose an account while sign-in is still in progress.
    IF NEW.status IN ('sign_in', 'checkpoint') AND (TG_OP = 'INSERT' OR OLD.account_id IS NULL) THEN
        NEW.account_id := NULL;
        NEW.account_graphkit_id := NULL;
    ELSIF NEW.status = 'succeeded' AND NEW.account_id IS NULL AND NEW.charged_micros = 0 THEN
        NEW.status := 'sign_in';
    END IF;
    RETURN NEW;
END
$$;

CREATE TRIGGER guard_social_connection BEFORE INSERT OR UPDATE OF status ON public.social_connect_sessions
    FOR EACH ROW WHEN (NEW.kind = 'connect')
    EXECUTE FUNCTION public.guard_social_connection();

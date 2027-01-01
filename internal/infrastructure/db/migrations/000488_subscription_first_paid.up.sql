-- When a workspace or an agency first started paying, for acquisition reports.
-- NULL on a paying row means it started before this was recorded.
ALTER TABLE public.subscriptions ADD COLUMN IF NOT EXISTS first_paid_at timestamptz;
ALTER TABLE public.agencies ADD COLUMN IF NOT EXISTS first_paid_at timestamptz;

-- A period that began within a month of the row is the first one there was.
-- Stripe opens a period when a trial ends, before charging for it, so a past
-- trial proves a payment only while the subscription is active.
UPDATE public.subscriptions SET first_paid_at = current_period_start
WHERE stripe_subscription_id IS NOT NULL
  AND status IN ('active', 'past_due', 'canceled', 'unpaid', 'paused')
  AND current_period_start < created_at + interval '1 month'
  AND (trial_end IS NULL OR (status = 'active' AND trial_end <= current_period_start));

UPDATE public.agencies SET first_paid_at = current_period_start
WHERE stripe_subscription_id IS NOT NULL
  AND status IN ('active', 'past_due', 'canceled', 'unpaid', 'paused')
  AND current_period_start < created_at + interval '1 month';

-- Otherwise the first billing event in the audit trail, where the trail covers the workspace's whole life.
UPDATE public.subscriptions s SET first_paid_at = GREATEST(first_event.at, s.trial_end)
FROM (
    SELECT p.id, (
        SELECT min(l.created_at) FROM public.audit_logs l
        WHERE l.organization_id = p.organization_id AND l.entity_type = 'subscription'
          AND l.entity_id = p.id AND l.action = 'update'
    ) AS at
    FROM public.subscriptions p
    WHERE p.first_paid_at IS NULL AND p.stripe_subscription_id IS NOT NULL
      AND p.status IN ('active', 'past_due', 'canceled', 'unpaid', 'paused')
      AND (p.trial_end IS NULL OR (p.status = 'active' AND p.trial_end <= p.current_period_start))
      AND p.created_at > (SELECT min(created_at) FROM public.audit_logs)
) first_event
WHERE s.id = first_event.id AND first_event.at IS NOT NULL;

-- A trigger, so a previous release still running stamps it too. Only the step
-- from not yet paying to paying counts: a renewal or a return never does, unless
-- the cancelled subscription had not got past its trial. Agencies have no trial
-- columns, so those are read through jsonb.
CREATE OR REPLACE FUNCTION public.stamp_first_paid() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.first_paid_at IS NULL
       AND NEW.stripe_subscription_id IS NOT NULL
       AND NEW.status::text IN ('active', 'past_due')
       AND (TG_OP = 'INSERT'
            OR OLD.stripe_subscription_id IS NULL
            OR OLD.status::text IN ('trialing', 'incomplete')
            OR (OLD.status::text = 'canceled'
                AND (to_jsonb(OLD) ->> 'current_period_start')::timestamptz < (to_jsonb(OLD) ->> 'trial_end')::timestamptz)) THEN
        NEW.first_paid_at := now();
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER subscriptions_first_paid BEFORE INSERT OR UPDATE ON public.subscriptions
    FOR EACH ROW EXECUTE FUNCTION public.stamp_first_paid();
CREATE TRIGGER agencies_first_paid BEFORE INSERT OR UPDATE ON public.agencies
    FOR EACH ROW EXECUTE FUNCTION public.stamp_first_paid();

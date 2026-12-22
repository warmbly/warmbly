SET LOCAL lock_timeout = '10s';

CREATE TABLE public.suppression_lifts (
    organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
    email text NOT NULL,
    lifted_at timestamptz NOT NULL,
    PRIMARY KEY (organization_id, email)
);

-- Only the application can tell which legacy spellings name the same mailbox.
CREATE FUNCTION public.suppression_repair_lock_key(workspace uuid) RETURNS bigint
LANGUAGE sql IMMUTABLE AS $$
    SELECT hashtextextended('suppression_repair:' || workspace::text, 0)
$$;

-- Removals and imports share the lock. Only an applying repair takes it exclusively.
CREATE FUNCTION public.lock_suppression_lift() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock_shared(public.suppression_repair_lock_key(NEW.organization_id));
    RETURN NEW;
END;
$$;

CREATE TRIGGER lock_suppression_lift AFTER INSERT OR UPDATE ON public.suppression_lifts
FOR EACH ROW EXECUTE FUNCTION public.lock_suppression_lift();

-- Capture removals in the same transaction, including during a rolling upgrade.
CREATE FUNCTION public.remember_suppression_lift() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.id::text = current_setting('warmbly.merging_suppression', true) THEN
        RETURN OLD;
    END IF;
    INSERT INTO public.suppression_lifts AS lifts (organization_id, email, lifted_at)
    SELECT OLD.organization_id, OLD.email, clock_timestamp()
    WHERE EXISTS (SELECT 1 FROM public.organizations WHERE id = OLD.organization_id)
    ON CONFLICT (organization_id, email) DO UPDATE
    SET lifted_at = GREATEST(lifts.lifted_at, EXCLUDED.lifted_at);
    RETURN OLD;
END;
$$;

CREATE TRIGGER remember_suppression_lift AFTER DELETE ON public.suppressed_recipients
FOR EACH ROW WHEN (OLD.kind = 'email')
EXECUTE FUNCTION public.remember_suppression_lift();

-- Only the suppression that switched this contact off can restore the flag.
ALTER TABLE public.contacts ADD COLUMN subscription_suppression_id uuid;

CREATE FUNCTION public.clear_subscription_suppression() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.subscription_suppression_id := NULL;
    RETURN NEW;
END;
$$;

-- An explicit opt-out counts even if the contact was already off, including on older writers.
CREATE TRIGGER contact_subscription_decision BEFORE UPDATE OF subscribed ON public.contacts
FOR EACH ROW WHEN (OLD.subscription_suppression_id IS NOT NULL
                   AND NEW.subscription_suppression_id = OLD.subscription_suppression_id)
EXECUTE FUNCTION public.clear_subscription_suppression();

CREATE TRIGGER contact_subscription_address BEFORE UPDATE OF email ON public.contacts
FOR EACH ROW WHEN (OLD.subscription_suppression_id IS NOT NULL AND LOWER(OLD.email) IS DISTINCT FROM LOWER(NEW.email))
EXECUTE FUNCTION public.clear_subscription_suppression();

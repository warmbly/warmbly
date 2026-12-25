SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '10s';

-- A payment written by the previous release needs reconciliation before its first submission.
ALTER TABLE public.organization_tolt_payments ADD COLUMN credits_checked boolean NOT NULL DEFAULT false;

-- Keep the immutable billing reference while the live workspace link follows deletion.
ALTER TABLE public.organization_tolt_referrals
    ADD COLUMN active_organization_id uuid,
    ADD COLUMN identity_erased_at timestamptz,
    ADD CONSTRAINT tolt_active_workspace_matches CHECK (active_organization_id IS NULL OR active_organization_id = organization_id);

-- Also populate the link for inserts from the previous release.
CREATE FUNCTION public.tolt_link_workspace() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        NEW.active_organization_id := NEW.organization_id;
    ELSIF NEW.active_organization_id IS NULL THEN
        -- Previous workers join the signup user when selecting leads for retry.
        NEW.signup_user_id := NULL;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER tolt_link_workspace BEFORE INSERT OR UPDATE OF active_organization_id ON public.organization_tolt_referrals
    FOR EACH ROW EXECUTE FUNCTION public.tolt_link_workspace();

UPDATE public.organization_tolt_referrals SET active_organization_id = organization_id;

CREATE INDEX organization_tolt_active_workspace ON public.organization_tolt_referrals (active_organization_id);
CREATE INDEX organization_tolt_pending_erasure ON public.organization_tolt_referrals
    (lead_attempted_at NULLS FIRST) WHERE identity_erased_at IS NULL AND (active_organization_id IS NULL OR signup_user_id IS NULL);
CREATE INDEX organization_tolt_invoice ON public.organization_tolt_payments (invoice_id);

-- Acquire the workspace lock only after building the indexes and populating the link.
ALTER TABLE public.organization_tolt_referrals
    ADD FOREIGN KEY (active_organization_id) REFERENCES public.organizations(id) ON DELETE SET NULL,
    DROP CONSTRAINT organization_tolt_referrals_organization_id_fkey;

-- Keep manual review outside the queue read by all generations of the Dub worker.
CREATE TABLE public.organization_dub_clicks (
    organization_id uuid PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
    dub_click_id text NOT NULL CHECK (char_length(dub_click_id) BETWEEN 1 AND 64),
    created_at timestamptz NOT NULL DEFAULT now()
);

-- Only reports queued by the legacy integration can be sent to Dub.
ALTER TABLE public.organization_partner_referrals ADD COLUMN manual_review boolean NOT NULL DEFAULT false;

-- A payment written by the previous release needs reconciliation before its first submission.
ALTER TABLE public.organization_tolt_payments ADD COLUMN credits_checked boolean NOT NULL DEFAULT false;

-- Keep the immutable billing reference while the live workspace link follows deletion.
ALTER TABLE public.organization_tolt_referrals
    ADD COLUMN active_organization_id uuid REFERENCES public.organizations(id) ON DELETE SET NULL,
    ADD COLUMN identity_erased_at timestamptz,
    ADD CONSTRAINT tolt_active_workspace_matches CHECK (active_organization_id IS NULL OR active_organization_id = organization_id);

-- Also populate the link for inserts from the previous release.
CREATE FUNCTION public.tolt_link_workspace() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.active_organization_id := NEW.organization_id;
    RETURN NEW;
END $$;

CREATE TRIGGER tolt_link_workspace BEFORE INSERT ON public.organization_tolt_referrals
    FOR EACH ROW EXECUTE FUNCTION public.tolt_link_workspace();

UPDATE public.organization_tolt_referrals SET active_organization_id = organization_id;
ALTER TABLE public.organization_tolt_referrals DROP CONSTRAINT organization_tolt_referrals_organization_id_fkey;

CREATE INDEX organization_tolt_active_workspace ON public.organization_tolt_referrals (active_organization_id);
CREATE INDEX organization_tolt_pending_erasure ON public.organization_tolt_referrals
    (lead_attempted_at NULLS FIRST) WHERE identity_erased_at IS NULL AND (active_organization_id IS NULL OR signup_user_id IS NULL);
CREATE INDEX organization_tolt_invoice ON public.organization_tolt_payments (invoice_id);

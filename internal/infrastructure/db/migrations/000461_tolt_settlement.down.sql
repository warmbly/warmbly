LOCK TABLE public.organization_tolt_referrals IN ACCESS EXCLUSIVE MODE;
LOCK TABLE public.organization_partner_referrals IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.organization_partner_referrals WHERE manual_review) THEN
        RAISE EXCEPTION 'Preserve local legacy click records before rollback';
    END IF;
    IF EXISTS (SELECT 1 FROM public.organization_tolt_referrals WHERE active_organization_id IS NULL OR identity_erased_at IS NOT NULL) THEN
        RAISE EXCEPTION 'Preserve detached settlements and erased identities before rollback';
    END IF;
END $$;
ALTER TABLE public.organization_tolt_referrals ADD CONSTRAINT organization_tolt_referrals_organization_id_fkey
    FOREIGN KEY (organization_id) REFERENCES public.organizations(id) ON DELETE CASCADE;
DROP TRIGGER tolt_link_workspace ON public.organization_tolt_referrals;
DROP FUNCTION public.tolt_link_workspace();
DROP INDEX public.organization_tolt_invoice;
ALTER TABLE public.organization_tolt_referrals DROP COLUMN active_organization_id, DROP COLUMN identity_erased_at;
ALTER TABLE public.organization_partner_referrals DROP COLUMN manual_review;
ALTER TABLE public.organization_tolt_payments DROP COLUMN credits_checked;

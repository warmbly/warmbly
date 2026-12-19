SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '10s';
LOCK TABLE public.organization_tolt_referrals, public.organization_tolt_payments, public.organization_dub_clicks IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.organization_dub_clicks) THEN
        RAISE EXCEPTION 'Preserve local legacy click records before rollback';
    END IF;
    IF EXISTS (SELECT 1 FROM public.organization_tolt_payments WHERE amount_cents > 0 AND NOT credits_checked AND transaction_id IS NULL) THEN
        RAISE EXCEPTION 'Reconcile pending partner payments before rollback';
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
DROP TABLE public.organization_dub_clicks;
ALTER TABLE public.organization_tolt_payments DROP COLUMN credits_checked;

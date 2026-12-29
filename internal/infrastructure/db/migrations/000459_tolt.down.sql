LOCK TABLE public.organization_tolt_referrals, public.organization_tolt_payments IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.organization_tolt_referrals) THEN
        RAISE EXCEPTION 'Preserve Tolt referrals and payments before rolling back';
    END IF;
END $$;
DROP TABLE public.organization_tolt_payments;
DROP TABLE public.organization_tolt_referrals;

SET LOCAL lock_timeout = '10s';

DROP TRIGGER guard_social_connection ON public.social_connect_sessions;
DROP FUNCTION public.guard_social_connection();
DROP TRIGGER reset_social_period ON public.social_accounts;
DROP FUNCTION public.reset_social_period();
DROP TRIGGER resolve_social_prepayment ON public.social_accounts;
DROP FUNCTION public.resolve_social_prepayment();
DROP TRIGGER cover_social_renewal ON public.social_accounts;
DROP FUNCTION public.cover_social_renewal();
DROP FUNCTION public.lock_social_allowance(uuid);
DROP FUNCTION public.first_social_seat(uuid);
DROP FUNCTION public.social_billing_plan(uuid);
ALTER TABLE public.social_accounts
    DROP COLUMN prior_paid_key,
    DROP COLUMN prior_paid_micros,
    DROP COLUMN prior_paid_through,
    DROP COLUMN included_through,
    DROP COLUMN unpaid_removal_at;

DROP TRIGGER guard_social_connection ON public.social_connect_sessions;
DROP FUNCTION public.guard_social_connection();
DROP TRIGGER cover_social_renewal ON public.social_accounts;
DROP FUNCTION public.cover_social_renewal();
DROP FUNCTION public.lock_social_allowance(uuid);
DROP FUNCTION public.first_social_seat(uuid);
DROP FUNCTION public.social_billing_plan(uuid);

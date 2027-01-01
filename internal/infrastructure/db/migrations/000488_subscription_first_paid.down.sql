DROP TRIGGER IF EXISTS agencies_first_paid ON public.agencies;
DROP TRIGGER IF EXISTS subscriptions_first_paid ON public.subscriptions;
DROP FUNCTION IF EXISTS public.stamp_first_paid();
ALTER TABLE public.agencies DROP COLUMN IF EXISTS first_paid_at;
ALTER TABLE public.subscriptions DROP COLUMN IF EXISTS first_paid_at;

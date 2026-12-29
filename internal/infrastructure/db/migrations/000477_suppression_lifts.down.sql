DROP TRIGGER contact_subscription_address ON public.contacts;
DROP TRIGGER contact_subscription_decision ON public.contacts;
DROP FUNCTION public.clear_subscription_suppression();
ALTER TABLE public.contacts DROP COLUMN subscription_suppression_id;
DROP TRIGGER remember_suppression_lift ON public.suppressed_recipients;
DROP FUNCTION public.remember_suppression_lift();
DROP TABLE public.suppression_lifts;
DROP FUNCTION public.lock_suppression_lift();
DROP FUNCTION public.suppression_repair_lock_key(uuid);

DROP TRIGGER remember_suppression_lift ON public.suppressed_recipients;
DROP FUNCTION public.remember_suppression_lift();
DROP TABLE public.suppression_lifts;
DROP FUNCTION public.lock_suppression_lift();
DROP FUNCTION public.suppression_repair_lock_key(uuid);

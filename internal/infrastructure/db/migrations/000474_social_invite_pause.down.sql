SET LOCAL lock_timeout = '10s';

DROP TRIGGER keep_social_invite_pause ON public.social_accounts;
DROP FUNCTION public.keep_social_invite_pause();

SET LOCAL lock_timeout = '10s';

DROP TRIGGER keep_social_invite_pause ON public.social_accounts;
DROP FUNCTION public.keep_social_invite_pause();

-- GraphKit no longer pauses invitations for low acceptance. The previous release
-- still holds campaign invites while a stored snapshot carries a pause.
UPDATE public.social_accounts SET snapshot = snapshot - 'invite_pause'
WHERE jsonb_typeof(snapshot) = 'object' AND snapshot ? 'invite_pause';

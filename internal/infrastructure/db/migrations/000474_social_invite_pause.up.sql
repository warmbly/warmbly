SET LOCAL lock_timeout = '10s';

-- Older writers omit the field even when refreshing the same GraphKit revision.
CREATE FUNCTION public.keep_social_invite_pause() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.snapshot := jsonb_set(NEW.snapshot, '{invite_pause}', OLD.snapshot->'invite_pause');
    RETURN NEW;
END;
$$;

CREATE TRIGGER keep_social_invite_pause BEFORE UPDATE OF snapshot ON public.social_accounts
FOR EACH ROW WHEN (
    NEW.channel = 'linkedin' AND OLD.graphkit_id = NEW.graphkit_id AND OLD.organization_id = NEW.organization_id
    AND jsonb_typeof(OLD.snapshot->'invite_pause') = 'string'
    AND jsonb_typeof(NEW.snapshot) = 'object' AND NOT (NEW.snapshot ? 'invite_pause')
)
EXECUTE FUNCTION public.keep_social_invite_pause();

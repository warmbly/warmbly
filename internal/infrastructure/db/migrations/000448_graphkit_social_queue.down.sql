DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.social_actions WHERE graphkit_connection_id IS NOT NULL AND status IN ('pending', 'queued', 'running')) THEN
        RAISE EXCEPTION 'Retain the GraphKit queue identity while social actions are outstanding';
    END IF;
END;
$$;
ALTER TABLE public.social_actions DROP COLUMN graphkit_connection_id;

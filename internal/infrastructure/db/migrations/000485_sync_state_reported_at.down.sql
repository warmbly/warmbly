SET LOCAL lock_timeout = '10s';

ALTER TABLE public.email_sync_state
    DROP COLUMN IF EXISTS reported_at;

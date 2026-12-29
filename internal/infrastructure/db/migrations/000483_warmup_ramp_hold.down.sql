SET LOCAL lock_timeout = '10s';

ALTER TABLE public.email_accounts
    DROP COLUMN IF EXISTS warmup_held_at;

-- Who decides a mailbox's warmup volume. NULL resolves on read (see warmupVolumeModeSQL), so no backfill.
ALTER TABLE public.email_accounts ADD COLUMN IF NOT EXISTS warmup_volume_mode text;
ALTER TABLE public.email_accounts DROP CONSTRAINT IF EXISTS email_accounts_warmup_volume_mode_check;
ALTER TABLE public.email_accounts ADD CONSTRAINT email_accounts_warmup_volume_mode_check
    CHECK (warmup_volume_mode IN ('auto', 'manual')) NOT VALID;

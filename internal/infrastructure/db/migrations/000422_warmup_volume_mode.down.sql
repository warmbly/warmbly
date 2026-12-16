ALTER TABLE public.email_accounts DROP CONSTRAINT IF EXISTS email_accounts_warmup_volume_mode_check;
ALTER TABLE public.email_accounts DROP COLUMN IF EXISTS warmup_volume_mode;

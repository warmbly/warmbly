-- Premium pool members go back to the Regular pool before the pool goes.
UPDATE public.warmup_pool_participants
   SET pool_id = '77777777-aaaa-0000-0000-000000000002'
 WHERE pool_id = '77777777-aaaa-0000-0000-000000000003';
DELETE FROM public.warmup_pools WHERE id = '77777777-aaaa-0000-0000-000000000003';
UPDATE public.warmup_pools SET name = 'Premium warmup pool'
 WHERE id = '77777777-aaaa-0000-0000-000000000002' AND name = 'Regular warmup pool';

ALTER TABLE public.plans DROP CONSTRAINT IF EXISTS plans_premium_pool_included_check;
ALTER TABLE public.plans DROP COLUMN IF EXISTS premium_pool_included;
ALTER TABLE public.subscriptions DROP COLUMN IF EXISTS premium_pool_stripe_item_id;
ALTER TABLE public.subscriptions DROP CONSTRAINT IF EXISTS subscriptions_premium_pool_size_check;
ALTER TABLE public.subscriptions DROP COLUMN IF EXISTS premium_pool_size;
DROP INDEX IF EXISTS public.idx_email_accounts_warmup_top_admitted;
ALTER TABLE public.email_accounts DROP CONSTRAINT IF EXISTS email_accounts_warmup_top_preference_check;
ALTER TABLE public.email_accounts DROP COLUMN IF EXISTS warmup_top_preference;
ALTER TABLE public.email_accounts DROP COLUMN IF EXISTS warmup_top_admitted_at;

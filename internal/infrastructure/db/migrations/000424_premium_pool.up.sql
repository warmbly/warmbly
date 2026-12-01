-- The Premium pool: a paid warmup tier above the Regular pool every paid plan
-- includes. Expand only; the previous release reads none of it, and nothing
-- is admitted until an operator turns the tier on.

INSERT INTO public.warmup_pools (id, pool_type, name, description)
VALUES ('77777777-aaaa-0000-0000-000000000003', 'top', 'Premium warmup pool', 'Created at install')
ON CONFLICT (id) DO NOTHING;
UPDATE public.warmup_pools SET name = 'Regular warmup pool'
 WHERE id = '77777777-aaaa-0000-0000-000000000002' AND name = 'Premium warmup pool';

-- When the admission sweep gave the mailbox a Premium pool slot; NULL is none.
ALTER TABLE public.email_accounts ADD COLUMN IF NOT EXISTS warmup_top_admitted_at timestamptz;
-- The owner's say over the slot: auto ranks it, prefer fills it first, never keeps it out.
ALTER TABLE public.email_accounts ADD COLUMN IF NOT EXISTS warmup_top_preference text NOT NULL DEFAULT 'auto';
ALTER TABLE public.email_accounts DROP CONSTRAINT IF EXISTS email_accounts_warmup_top_preference_check;
ALTER TABLE public.email_accounts ADD CONSTRAINT email_accounts_warmup_top_preference_check
    CHECK (warmup_top_preference IN ('auto', 'prefer', 'never')) NOT VALID;
CREATE INDEX IF NOT EXISTS idx_email_accounts_warmup_top_admitted
    ON public.email_accounts (organization_id) WHERE warmup_top_admitted_at IS NOT NULL;

-- The size the workspace bought, and the Stripe subscription item charging it.
ALTER TABLE public.subscriptions ADD COLUMN IF NOT EXISTS premium_pool_size integer NOT NULL DEFAULT 0;
ALTER TABLE public.subscriptions DROP CONSTRAINT IF EXISTS subscriptions_premium_pool_size_check;
ALTER TABLE public.subscriptions ADD CONSTRAINT subscriptions_premium_pool_size_check
    CHECK (premium_pool_size >= 0) NOT VALID;
ALTER TABLE public.subscriptions ADD COLUMN IF NOT EXISTS premium_pool_stripe_item_id text;

-- The Premium pool size a plan includes: 250 on Business, 1,000 on Agency Pro.
ALTER TABLE public.plans ADD COLUMN IF NOT EXISTS premium_pool_included integer NOT NULL DEFAULT 0;
ALTER TABLE public.plans DROP CONSTRAINT IF EXISTS plans_premium_pool_included_check;
ALTER TABLE public.plans ADD CONSTRAINT plans_premium_pool_included_check CHECK (premium_pool_included >= 0);
UPDATE public.plans SET premium_pool_included = 250
 WHERE (id = '00000000-0000-0000-0000-000000000130' OR lower(name) LIKE 'business%') AND premium_pool_included = 0;
UPDATE public.plans SET premium_pool_included = 1000
 WHERE id = '00000000-0000-0000-0000-0000000000a2' AND premium_pool_included = 0;

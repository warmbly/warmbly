-- The Premium pool's tier, above 'premium' (the Regular pool every paid plan
-- includes). Its own migration: a new enum value cannot be used in the
-- transaction that adds it, and 000424 seeds the pool with it.
ALTER TYPE public.warmup_pool_type ADD VALUE IF NOT EXISTS 'top';

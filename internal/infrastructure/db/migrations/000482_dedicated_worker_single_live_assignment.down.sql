-- Released duplicates are not restored: each was a second organization on a worker reserved for another.
DROP INDEX IF EXISTS public.idx_unique_active_dedicated_worker;

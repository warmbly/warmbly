-- A reserved worker belongs to one organization. unique_active_worker meant this, but a NULL released_at never conflicts.
BEGIN;

-- Hold off concurrent reservations so none lands between the release below and the index build.
LOCK TABLE public.dedicated_worker_assignments IN SHARE ROW EXCLUSIVE MODE;

-- Keep each worker's earliest live reservation. Releases start after the latest stored one, a microsecond apart within a worker, since (worker_id, released_at) and (organization_id, released_at) are unique.
WITH base AS (
    SELECT GREATEST(now(), max(released_at) + interval '1 microsecond') AS at
      FROM public.dedicated_worker_assignments
), ranked AS (
    SELECT id, row_number() OVER (PARTITION BY worker_id ORDER BY assigned_at, id) AS rn
      FROM public.dedicated_worker_assignments
     WHERE released_at IS NULL
)
UPDATE public.dedicated_worker_assignments d
   SET released_at = b.at + (r.rn - 2) * interval '1 microsecond'
  FROM ranked r, base b
 WHERE d.id = r.id AND r.rn > 1;

CREATE UNIQUE INDEX IF NOT EXISTS idx_unique_active_dedicated_worker
    ON public.dedicated_worker_assignments (worker_id) WHERE released_at IS NULL;

COMMIT;

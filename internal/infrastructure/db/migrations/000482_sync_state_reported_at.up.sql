-- Fail the deploy rather than queue sync reports behind a lock we cannot get.
SET LOCAL lock_timeout = '10s';

-- Ordering stamp of the last report that carried one (the worker's clock, or 1 ms past the stamp before it), so an older one delivered later is refused; nullable and never backfilled, so older releases need not know it.
ALTER TABLE public.email_sync_state
    ADD COLUMN reported_at timestamptz;

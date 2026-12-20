CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_warmup_tasks_dispatch_started
    ON warmup_tasks (dispatch_started_at)
    WHERE dispatch_started_at IS NOT NULL;

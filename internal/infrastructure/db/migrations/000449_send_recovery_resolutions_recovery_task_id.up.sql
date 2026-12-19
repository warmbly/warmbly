CREATE INDEX CONCURRENTLY IF NOT EXISTS send_recovery_resolutions_recovery_task_id_idx
    ON public.send_recovery_resolutions (recovery_task_id) WHERE recovery_task_id IS NOT NULL;

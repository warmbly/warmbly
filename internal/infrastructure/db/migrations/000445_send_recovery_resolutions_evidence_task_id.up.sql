CREATE INDEX CONCURRENTLY IF NOT EXISTS send_recovery_resolutions_evidence_task_id_idx
    ON public.send_recovery_resolutions (evidence_task_id) WHERE evidence_task_id IS NOT NULL;

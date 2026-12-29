CREATE INDEX CONCURRENTLY IF NOT EXISTS email_account_transport_recovery_source_task_id_idx
    ON public.email_account_transport_recovery (source_task_id) WHERE source_task_id IS NOT NULL;

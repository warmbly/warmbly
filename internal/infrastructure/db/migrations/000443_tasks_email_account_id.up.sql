CREATE INDEX CONCURRENTLY IF NOT EXISTS tasks_email_account_id_idx
    ON public.tasks (email_account_id);

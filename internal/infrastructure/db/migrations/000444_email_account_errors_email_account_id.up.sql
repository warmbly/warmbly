CREATE INDEX CONCURRENTLY IF NOT EXISTS email_account_errors_email_account_id_idx
    ON public.email_account_errors (email_account_id);

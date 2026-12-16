-- Alone in its file for CONCURRENTLY. The mailboxes holding a Premium pool slot, by workspace.
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_email_accounts_warmup_top_admitted
    ON public.email_accounts (organization_id)
    WHERE warmup_top_admitted_at IS NOT NULL;

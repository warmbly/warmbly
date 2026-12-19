CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_warmup_received_pair
    ON warmup_received (sender_account_id, email_account_id, created_at);

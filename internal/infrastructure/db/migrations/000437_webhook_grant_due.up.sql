CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_webhook_deliveries_grant_due
    ON webhook_deliveries (next_attempt_at) WHERE status IN ('pending', 'grant_pending');

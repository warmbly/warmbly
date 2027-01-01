CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_social_actions_graphkit_receipts
    ON public.social_actions (organization_id, graphkit_connection_id, graphkit_receipt_after, id)
    WHERE status='failed' AND error_code='link_ended';

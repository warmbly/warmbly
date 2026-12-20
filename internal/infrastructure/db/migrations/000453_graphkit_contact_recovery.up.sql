CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_social_actions_contact_recovery
    ON public.social_actions (organization_id, graphkit_workspace_id, completed_at, id)
    WHERE contact_state_pending;

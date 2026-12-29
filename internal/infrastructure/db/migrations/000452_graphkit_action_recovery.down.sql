ALTER TABLE public.social_contact_state DROP COLUMN invite_updated_at;
ALTER TABLE public.social_actions
    DROP COLUMN contact_state_pending,
    DROP COLUMN graphkit_social_only,
    DROP COLUMN graphkit_workspace_id;

-- A new grant can reconcile the same workspace's history without retaining a credential.
ALTER TABLE public.social_actions
    ADD COLUMN graphkit_workspace_id uuid,
    ADD COLUMN graphkit_social_only boolean,
    ADD COLUMN contact_state_pending boolean NOT NULL DEFAULT false;

ALTER TABLE public.social_contact_state ADD COLUMN invite_updated_at timestamptz;

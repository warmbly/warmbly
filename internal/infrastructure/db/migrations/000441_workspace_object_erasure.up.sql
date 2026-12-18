-- Deleting a workspace removed its rows and left its uploaded files behind.
-- campaign_attachments and email_images cascade with the workspace; the objects
-- their keys name did not, and once the rows are gone nothing points at them,
-- so they could never be found or removed afterwards.
--
-- Deleting an object is work against the blob store, which no transaction can
-- do and which must survive the process that started it. The delete records
-- each key here in its own transaction, and the workspace_object_erasure job
-- works them off, as mailbox_erasures does for a mailbox's synced mail.

CREATE TABLE public.workspace_object_erasures (
    id uuid DEFAULT gen_random_uuid() PRIMARY KEY,
    -- Deliberately NOT a foreign key: the row exists to outlive the workspace.
    -- It is a label for logs.
    organization_id uuid NOT NULL,
    object_key text NOT NULL,

    -- Finishing deletes the row, so the table holds only outstanding work.
    attempts integer DEFAULT 0 NOT NULL,
    last_error text DEFAULT ''::text NOT NULL,
    next_attempt_at timestamp with time zone DEFAULT now() NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

COMMENT ON TABLE public.workspace_object_erasures IS
    'Objects still owed deletion from the blob store for a deleted workspace: its campaign attachments and email images. The row is deleted once the object is, so the table holds only outstanding work.';

-- The claim reads due work, oldest first, and nothing else.
CREATE INDEX idx_workspace_object_erasures_due
    ON public.workspace_object_erasures USING btree (next_attempt_at);

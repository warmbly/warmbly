-- Files a workspace uploads to attach to a unibox reply or an agent draft. The
-- bytes live in private object storage under unibox-attachments/<org>/; the row is the
-- organization's record of them and what the storage quota counts. A reply or a
-- draft names files by id, and a send resolves them within the same organization.
-- user_id is nullable so an offboarded member's uploads stay with the workspace.
CREATE TABLE IF NOT EXISTS unibox_attachments (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    user_id         uuid REFERENCES users(id) ON DELETE SET NULL,
    filename        text NOT NULL,
    -- Summed into the storage quota, so an imported row cannot lower it.
    size            bigint NOT NULL CHECK (size >= 0),
    mime_type       text NOT NULL,
    s3_key          text NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_unibox_attachments_org
    ON unibox_attachments (organization_id);

-- The files a queued unibox send carries, and the files a pending agent draft
-- will carry when a person approves it. Empty is the previous behavior.
ALTER TABLE email_tasks
    ADD COLUMN IF NOT EXISTS attachment_ids uuid[] NOT NULL DEFAULT '{}';

-- The agent draft whose approval queued this send, so a send refused because
-- one of its files is gone puts the draft back up for review. No foreign key:
-- a draft deleted or left out of an import just leaves nothing to reopen.
ALTER TABLE email_tasks
    ADD COLUMN IF NOT EXISTS ai_draft_id uuid;

ALTER TABLE ai_thread_drafts
    ADD COLUMN IF NOT EXISTS attachment_ids uuid[] NOT NULL DEFAULT '{}';

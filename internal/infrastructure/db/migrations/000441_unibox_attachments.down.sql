ALTER TABLE ai_thread_drafts
    DROP COLUMN IF EXISTS attachment_ids;

ALTER TABLE email_tasks
    DROP COLUMN IF EXISTS ai_draft_id;

ALTER TABLE email_tasks
    DROP COLUMN IF EXISTS attachment_ids;

DROP TABLE IF EXISTS unibox_attachments;

-- Existing and manually written drafts always require review.
ALTER TABLE organizations
    ADD COLUMN inbox_reply_rules JSONB NOT NULL DEFAULT '{}'::jsonb,
    ADD COLUMN inbox_reply_authorized_by UUID;
ALTER TABLE ai_thread_drafts
    ADD COLUMN automatic_reply TEXT NOT NULL DEFAULT ''
        CHECK (automatic_reply IN ('', 'interested', 'details', 'meeting'));
CREATE INDEX ai_thread_drafts_auto_due ON ai_thread_drafts(created_at, id)
    WHERE status = 'pending' AND automatic_reply <> '';
CREATE INDEX ai_thread_drafts_auto_recipient ON ai_thread_drafts(organization_id, lower(to_addr), created_at)
    WHERE status = 'approved' AND automatic_reply <> '';

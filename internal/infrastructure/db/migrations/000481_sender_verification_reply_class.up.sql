SET LOCAL lock_timeout = '10s';

ALTER TABLE campaign_contact_progress
    DROP CONSTRAINT campaign_contact_progress_reply_class_chk,
    ADD CONSTRAINT campaign_contact_progress_reply_class_chk
    CHECK (reply_class IN ('', 'positive', 'negative', 'neutral', 'auto_reply', 'out_of_office', 'sender_verification', 'unsubscribe', 'unknown')) NOT VALID;

-- Keep the verdict across retries. The original link stays in the message body.
CREATE TABLE unibox_sender_verifications (
    unibox_email_id uuid PRIMARY KEY REFERENCES unibox_emails(id) ON DELETE CASCADE,
    campaign_id uuid,
    contact_id uuid,
    created_at timestamptz NOT NULL DEFAULT now(),
    resolved_at timestamptz,
    CHECK ((campaign_id IS NULL) = (contact_id IS NULL)),
    FOREIGN KEY (campaign_id, contact_id) REFERENCES campaign_leads(campaign_id, contact_id) ON DELETE SET NULL
);

CREATE INDEX idx_sender_verification_lead ON unibox_sender_verifications (campaign_id, contact_id) WHERE resolved_at IS NULL AND campaign_id IS NOT NULL;
CREATE INDEX idx_sender_verification_pending ON unibox_sender_verifications (unibox_email_id) WHERE resolved_at IS NULL;

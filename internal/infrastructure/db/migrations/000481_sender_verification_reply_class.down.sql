DROP TABLE IF EXISTS unibox_sender_verifications;

UPDATE campaign_contact_progress
SET reply_class = 'auto_reply'
WHERE reply_class = 'sender_verification';

ALTER TABLE campaign_contact_progress
    DROP CONSTRAINT IF EXISTS campaign_contact_progress_reply_class_chk;

ALTER TABLE campaign_contact_progress
    ADD CONSTRAINT campaign_contact_progress_reply_class_chk
    CHECK (reply_class IN ('', 'positive', 'negative', 'neutral', 'auto_reply', 'out_of_office', 'unsubscribe', 'unknown')) NOT VALID;

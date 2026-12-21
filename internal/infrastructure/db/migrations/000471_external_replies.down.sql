SET LOCAL lock_timeout = '10s';
-- Preserve existing manual pauses if the schema is explicitly removed.
DROP TRIGGER campaign_external_reply_pause ON campaign_leads;
DROP FUNCTION campaign_external_reply_pause();
ALTER TABLE campaign_leads DROP COLUMN external_reply_stops, DROP COLUMN prior_reply_hold;
DROP TABLE campaign_external_replies;

SET LOCAL lock_timeout = '10s';
LOCK TABLE campaign_external_replies IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM campaign_external_replies) THEN
        RAISE EXCEPTION 'Keep the external reply schema while reply history exists. Roll back the application only.';
    END IF;
END;
$$;
DROP TRIGGER campaign_external_reply_pause ON campaign_leads;
DROP FUNCTION campaign_external_reply_pause();
ALTER TABLE campaign_leads DROP COLUMN external_reply_stops, DROP COLUMN prior_reply_hold;
DROP TABLE campaign_external_replies;

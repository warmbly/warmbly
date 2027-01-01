SET LOCAL lock_timeout = '10s';
DROP TRIGGER check_external_reply_dispatch ON social_actions;
DROP FUNCTION check_external_reply_dispatch();
DROP TRIGGER release_external_reply_stops ON campaign_external_replies;
DROP FUNCTION release_external_reply_stops();

CREATE OR REPLACE FUNCTION campaign_external_reply_pause() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.external_reply_stops IS NOT DISTINCT FROM OLD.external_reply_stops THEN
        -- A later pause or resume takes ownership, including writes from a rollback release.
        IF (NEW.paused_at, NEW.paused_until, NEW.pause_reason, NEW.pause_source)
           IS DISTINCT FROM (OLD.paused_at, OLD.paused_until, OLD.pause_reason, OLD.pause_source) THEN
            NEW.external_reply_stops := NULL;
            NEW.prior_reply_hold := NULL;
        END IF;
    ELSIF OLD.external_reply_stops IS NULL THEN
        NEW.prior_reply_hold := jsonb_build_object('paused_at', OLD.paused_at, 'paused_until', OLD.paused_until,
            'pause_reason', OLD.pause_reason, 'pause_source', OLD.pause_source);
        IF OLD.paused_at IS NULL OR OLD.paused_until <= now() THEN
            NEW.paused_at := now();
        END IF;
        NEW.paused_until := NULL;
        NEW.pause_reason := 'External reply';
        NEW.pause_source := 'manual';
    ELSIF NEW.external_reply_stops IS NULL THEN
        NEW.paused_at := (OLD.prior_reply_hold->>'paused_at')::timestamptz;
        NEW.paused_until := (OLD.prior_reply_hold->>'paused_until')::timestamptz;
        NEW.pause_reason := OLD.prior_reply_hold->>'pause_reason';
        NEW.pause_source := OLD.prior_reply_hold->>'pause_source';
        NEW.prior_reply_hold := NULL;
        -- Review and copy membership can change while a response is on file.
        IF NEW.pause_source IN ('review','cc') OR NEW.paused_at IS NULL OR NEW.paused_until <= now() THEN
            SELECT c.email INTO NEW.pause_reason FROM campaign_lead_cc x JOIN contacts c ON c.id = x.contact_id
            WHERE x.campaign_id = NEW.campaign_id AND x.cc_contact_id = NEW.contact_id LIMIT 1;
            NEW.pause_source := CASE WHEN NEW.pause_reason IS NOT NULL THEN 'cc' WHEN NEW.review_pending_at IS NOT NULL THEN 'review' END;
            NEW.paused_at := CASE WHEN NEW.pause_source IS NOT NULL THEN now() END;
            NEW.paused_until := NULL;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

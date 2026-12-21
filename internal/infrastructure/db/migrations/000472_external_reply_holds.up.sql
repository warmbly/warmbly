SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION campaign_external_reply_pause() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    copied_by text;
BEGIN
    IF current_setting('warmbly.org_import', true) = 'on' THEN
        -- An older archive can replace ordinary pause fields without supplying reply ownership.
        IF NEW.external_reply_stops = OLD.external_reply_stops AND
           NEW.prior_reply_hold IS NOT DISTINCT FROM OLD.prior_reply_hold AND
           (NEW.paused_at IS NULL OR NEW.paused_until IS NOT NULL OR NEW.pause_source IS DISTINCT FROM 'manual'
            OR NEW.pause_reason IS DISTINCT FROM OLD.pause_reason) THEN
            NEW.paused_at := OLD.paused_at;
            NEW.paused_until := OLD.paused_until;
            NEW.pause_source := OLD.pause_source;
            NEW.pause_reason := OLD.pause_reason;
        END IF;
        RETURN NEW;
    END IF;
    IF NEW.external_reply_stops IS NOT DISTINCT FROM OLD.external_reply_stops THEN
        -- Legacy workspace-wide resumes do not name the reply ownership they would clear.
        IF NEW.paused_at IS NULL OR NEW.pause_source = 'review' THEN
            RETURN NULL;
        END IF;
        -- A replacement pause takes ownership.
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
        -- Campaign resume explicitly clears both fields. Undo removes just the stop ID.
        IF NEW.prior_reply_hold IS NULL THEN
            RETURN NEW;
        END IF;
        NEW.paused_at := (OLD.prior_reply_hold->>'paused_at')::timestamptz;
        NEW.paused_until := (OLD.prior_reply_hold->>'paused_until')::timestamptz;
        NEW.pause_reason := OLD.prior_reply_hold->>'pause_reason';
        NEW.pause_source := OLD.prior_reply_hold->>'pause_source';
        NEW.prior_reply_hold := NULL;
        -- Review and copy membership can change while a response is on file.
        IF NEW.pause_source IN ('review','cc') OR NEW.paused_at IS NULL OR NEW.paused_until <= now() THEN
            SELECT c.email INTO copied_by FROM campaign_lead_cc x JOIN contacts c ON c.id = x.contact_id
            WHERE x.campaign_id = NEW.campaign_id AND x.cc_contact_id = NEW.contact_id LIMIT 1;
            IF copied_by IS NOT NULL OR NEW.review_pending_at IS NOT NULL THEN
                NEW.pause_reason := copied_by;
                NEW.pause_source := CASE WHEN copied_by IS NOT NULL THEN 'cc' ELSE 'review' END;
                NEW.paused_at := now();
                NEW.paused_until := NULL;
            ELSIF NEW.pause_source IN ('review','cc') THEN
                NEW.pause_reason := NULL;
                NEW.pause_source := NULL;
                NEW.paused_at := NULL;
                NEW.paused_until := NULL;
            END IF;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

-- Removing the originating lead retires only its own stops in surviving campaigns.
CREATE FUNCTION release_external_reply_stops() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE campaign_leads cl
    SET external_reply_stops = NULLIF(array_remove(cl.external_reply_stops, OLD.id), '{}'::uuid[])
    FROM campaigns c
    WHERE cl.contact_id = OLD.contact_id AND cl.campaign_id = c.id AND c.organization_id = OLD.organization_id
      AND OLD.id = ANY(cl.external_reply_stops);
    RETURN OLD;
END;
$$;

CREATE TRIGGER release_external_reply_stops AFTER DELETE ON campaign_external_replies
FOR EACH ROW WHEN (OLD.stop_scope = 'all_active' AND OLD.undone_at IS NULL)
EXECUTE FUNCTION release_external_reply_stops();

-- Every supported dispatcher binds a sender before contacting the social provider.
CREATE FUNCTION check_external_reply_dispatch() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF current_setting('warmbly.org_import', true) = 'on' THEN
        RETURN NEW;
    END IF;
    PERFORM 1 FROM campaign_leads cl
    WHERE cl.campaign_id = NEW.campaign_id AND cl.contact_id = NEW.contact_id
      AND cl.external_reply_stops IS NULL FOR SHARE;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER check_external_reply_dispatch BEFORE UPDATE OF sender_attached_at ON social_actions
FOR EACH ROW WHEN (NEW.status = 'pending' AND NEW.campaign_id IS NOT NULL AND NEW.sender_attached_at IS NOT NULL)
EXECUTE FUNCTION check_external_reply_dispatch();

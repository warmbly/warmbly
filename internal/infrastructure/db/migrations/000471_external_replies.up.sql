SET LOCAL lock_timeout = '10s';

CREATE TABLE campaign_external_replies (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    campaign_id uuid NOT NULL,
    contact_id uuid NOT NULL,
    source text NOT NULL CHECK (source IN ('email','phone','sms','linkedin','whatsapp','in_person','other')),
    note text NOT NULL DEFAULT '' CHECK (length(note) <= 500),
    stop_scope text NOT NULL CHECK (stop_scope IN ('campaign','all_active','none')),
    recorded_by text NOT NULL,
    recorded_user_id uuid REFERENCES users(id) ON DELETE SET NULL,
    recorded_at timestamptz NOT NULL DEFAULT now(),
    undo_id uuid,
    undone_by text,
    undone_user_id uuid REFERENCES users(id) ON DELETE SET NULL,
    undone_at timestamptz,
    FOREIGN KEY (campaign_id, contact_id) REFERENCES campaign_leads(campaign_id, contact_id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX campaign_external_replies_active ON campaign_external_replies (campaign_id, contact_id) WHERE undone_at IS NULL;
CREATE INDEX campaign_external_replies_history ON campaign_external_replies (organization_id, contact_id, recorded_at DESC);
CREATE INDEX campaign_external_replies_lead ON campaign_external_replies (campaign_id, contact_id);

-- Mirror the stop into the manual pause slot that older schedulers and workers read.
ALTER TABLE campaign_leads ADD COLUMN external_reply_stops uuid[], ADD COLUMN prior_reply_hold jsonb;

CREATE FUNCTION campaign_external_reply_pause() RETURNS trigger LANGUAGE plpgsql AS $$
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

CREATE TRIGGER campaign_external_reply_pause BEFORE UPDATE OF external_reply_stops, paused_at, paused_until, pause_reason, pause_source
ON campaign_leads FOR EACH ROW WHEN (OLD.external_reply_stops IS NOT NULL OR NEW.external_reply_stops IS NOT NULL)
EXECUTE FUNCTION campaign_external_reply_pause();

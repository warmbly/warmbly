SET LOCAL lock_timeout = '10s';

-- These guards run after the 000331 isolation guards, which lock progress before the lead.
CREATE FUNCTION campaign_verification_dispatch_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF COALESCE(current_setting('warmbly.org_import', true), '') = 'on' THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' AND NEW.dispatched_at IS NOT DISTINCT FROM OLD.dispatched_at
       AND NEW.dispatch_task_id IS NOT DISTINCT FROM OLD.dispatch_task_id THEN
        RETURN NEW;
    END IF;
    -- ReserveSend treats an empty RETURNING result as a refused reservation.
    IF EXISTS (
        SELECT 1 FROM unibox_sender_verifications
        WHERE campaign_id = NEW.campaign_id AND contact_id = NEW.contact_id AND resolved_at IS NULL
    ) THEN
        RETURN NULL;
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER campaign_verification_dispatch_guard
    BEFORE INSERT OR UPDATE OF dispatched_at, dispatch_task_id ON campaign_contact_progress
    FOR EACH ROW WHEN (NEW.dispatched_at IS NOT NULL AND NEW.sent_at IS NULL)
    EXECUTE FUNCTION campaign_verification_dispatch_guard();

CREATE FUNCTION campaign_verification_executor_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF COALESCE(current_setting('warmbly.org_import', true), '') = 'on' THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.send_executor_started_at IS NOT NULL THEN
        RETURN NEW;
    END IF;
    -- A hold can land after reservation. BeginOutbound checks errors, not the affected row count.
    IF EXISTS (
        SELECT 1 FROM campaign_tasks ct
        JOIN unibox_sender_verifications v ON v.campaign_id = ct.campaign_id AND v.contact_id = ct.contact_id
        WHERE ct.task_id = NEW.id AND v.resolved_at IS NULL
    ) THEN
        RAISE EXCEPTION 'campaign lead awaits sender verification' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER campaign_verification_executor_guard
    BEFORE INSERT OR UPDATE OF send_executor_started_at ON tasks
    FOR EACH ROW WHEN (NEW.task_type = 'campaign' AND NEW.send_executor_started_at IS NOT NULL)
    EXECUTE FUNCTION campaign_verification_executor_guard();

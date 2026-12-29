-- One immutable payload per reservation, independent of the task's reporting lifetime.
CREATE TABLE outbound_message_bodies (
    task_id uuid NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    nonce uuid NOT NULL,
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    email_id uuid NOT NULL REFERENCES email_accounts(id) ON DELETE CASCADE,
    payload bytea NOT NULL,
    PRIMARY KEY (task_id, nonce)
);
ALTER TABLE outbound_message_bodies ALTER COLUMN payload SET STORAGE EXTERNAL;
CREATE INDEX outbound_message_bodies_mailbox ON outbound_message_bodies(email_id);
CREATE INDEX outbound_message_bodies_org ON outbound_message_bodies(organization_id);

-- The provider map, pending verification and visible inbox have different lifetimes.
CREATE TABLE mailbox_message_bodies (
    email_id uuid NOT NULL REFERENCES email_accounts(id) ON DELETE CASCADE,
    id uuid NOT NULL,
    organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    payload bytea NOT NULL,
    sent_digest bytea,
    unfiled_since timestamptz,
    PRIMARY KEY (email_id, id)
);
ALTER TABLE mailbox_message_bodies ALTER COLUMN payload SET STORAGE EXTERNAL;
-- Workspace exports select visible copies without indexing every timestamp twice.
CREATE INDEX mailbox_message_bodies_org ON mailbox_message_bodies(organization_id, (unfiled_since IS NULL));
CREATE INDEX mailbox_message_bodies_sent ON mailbox_message_bodies(email_id, sent_digest) WHERE sent_digest IS NOT NULL;
CREATE INDEX mailbox_message_bodies_unfiled ON mailbox_message_bodies(email_id, unfiled_since) WHERE unfiled_since IS NOT NULL;

-- Late blob arrivals and retries. No body bytes or object keys.
CREATE TABLE mailbox_body_backfill (
    id uuid PRIMARY KEY REFERENCES unibox_emails(id) ON DELETE CASCADE,
    retry_at timestamptz NOT NULL DEFAULT now(),
    attempts integer NOT NULL DEFAULT 0,
    last_error text CHECK (last_error IN ('missing', 'invalid', 'read', 'encryption'))
);
CREATE INDEX mailbox_body_backfill_due ON mailbox_body_backfill(retry_at, id);

-- Release only the settled reservation. Unknown outcomes keep their payload through reconciliation.
CREATE FUNCTION retire_outbound_message_body() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM outbound_message_bodies
    WHERE task_id = OLD.id AND nonce = OLD.send_executor_nonce AND email_id = OLD.email_account_id;
    RETURN NULL;
END;
$$;

CREATE TRIGGER retire_outbound_message_body
AFTER UPDATE OF send_executor_nonce, send_result_applied_at, send_released_at, warmup_send_retired_at ON tasks
FOR EACH ROW WHEN (OLD.send_executor_nonce IS NOT NULL AND (
    NEW.send_executor_nonce IS DISTINCT FROM OLD.send_executor_nonce OR
    NEW.send_released_at IS NOT NULL OR NEW.warmup_send_retired_at IS NOT NULL OR
    (NEW.send_result_applied_at IS NOT NULL AND NEW.send_result_state IN ('sent', 'failed'))
))
EXECUTE FUNCTION retire_outbound_message_body();

CREATE FUNCTION sync_inbox_message_body() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        UPDATE mailbox_message_bodies b SET unfiled_since = NULL, sent_digest = NULL
        FROM email_accounts a
        WHERE b.email_id = NEW.email_id AND b.id = NEW.id
          AND a.id = b.email_id AND a.organization_id = b.organization_id;
        -- A legacy arrival can land behind the migration cursor during a rolling upgrade.
        IF NOT FOUND AND EXISTS (SELECT 1 FROM admin_settings WHERE key = 'unibox.mailbox_body_backfill') THEN
            INSERT INTO mailbox_body_backfill(id) VALUES (NEW.id) ON CONFLICT DO NOTHING;
        END IF;
    ELSIF EXISTS (SELECT 1 FROM sync_arrival_outbox o
                  WHERE o.user_id = OLD.user_id AND o.email_id = OLD.email_id AND o.id = OLD.id AND o.stage = 0)
       OR EXISTS (SELECT 1 FROM unibox_pending_emails p
                  WHERE p.email_account_id = OLD.email_id AND p.id = OLD.id) THEN
        -- Replaying delivery can refile the same message without supplying its original again.
        UPDATE mailbox_message_bodies b SET unfiled_since = now()
        FROM email_accounts a
        WHERE b.email_id = OLD.email_id AND b.id = OLD.id
          AND a.id = b.email_id AND a.organization_id = b.organization_id;
    ELSE
        DELETE FROM mailbox_message_bodies b USING email_accounts a
        WHERE b.email_id = OLD.email_id AND b.id = OLD.id
          AND a.id = b.email_id AND a.organization_id = b.organization_id;
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER sync_inbox_message_body AFTER INSERT OR DELETE ON unibox_emails
FOR EACH ROW EXECUTE FUNCTION sync_inbox_message_body();

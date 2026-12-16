DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM outbound_message_bodies) OR EXISTS (SELECT 1 FROM mailbox_message_bodies) THEN
        RAISE EXCEPTION 'Retain the message body schema while stored bodies exist';
    END IF;
END;
$$;

DROP TRIGGER sync_inbox_message_body ON unibox_emails;
DROP FUNCTION sync_inbox_message_body();
DELETE FROM admin_settings WHERE key IN ('unibox.mailbox_body_backfill', 'unibox.message_body_rollout');
DROP TABLE mailbox_body_backfill;
DROP TRIGGER retire_outbound_message_body ON tasks;
DROP FUNCTION retire_outbound_message_body();
DROP TABLE mailbox_message_bodies;
DROP TABLE outbound_message_bodies;

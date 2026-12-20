DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM store_mailboxes WHERE pending_reserved_at IS NOT NULL)
       OR EXISTS (SELECT 1 FROM social_accounts WHERE pending_reserved_at IS NOT NULL OR deferred_paid_through = paid_through) THEN
        RAISE EXCEPTION 'Finish pending store reservations and deferred social charges before removing replay fields';
    END IF;
END $$;

ALTER TABLE social_accounts DROP COLUMN deferred_paid_through, DROP COLUMN pending_reserved_at;
ALTER TABLE store_mailboxes DROP COLUMN pending_reserved_at;

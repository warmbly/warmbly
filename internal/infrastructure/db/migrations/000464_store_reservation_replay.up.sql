ALTER TABLE store_mailboxes ADD COLUMN pending_reserved_at timestamptz;
ALTER TABLE social_accounts
    ADD COLUMN pending_reserved_at timestamptz,
    ADD COLUMN deferred_paid_through timestamptz;

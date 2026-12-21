DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM store_mailboxes WHERE pending_reserved_at IS NOT NULL)
       OR EXISTS (SELECT 1 FROM social_accounts WHERE pending_reserved_at IS NOT NULL OR deferred_paid_through = paid_through) THEN
        RAISE EXCEPTION 'Finish pending store reservations and deferred social charges before removing replay fields';
    END IF;
END $$;

DROP TRIGGER store_apply_resume_payment ON credit_ledger_transactions;
DROP FUNCTION store_apply_resume_payment();
DROP TRIGGER store_guard_pending_resume ON store_mailboxes;
DROP FUNCTION store_guard_pending_resume();

ALTER TABLE social_accounts DROP COLUMN deferred_paid_through, DROP COLUMN pending_reserved_at;
ALTER TABLE store_mailboxes DROP COLUMN pending_reserved_at;

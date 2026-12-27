ALTER TABLE store_mailboxes ADD COLUMN pending_reserved_at timestamptz;
ALTER TABLE social_accounts
    ADD COLUMN pending_reserved_at timestamptz,
    ADD COLUMN deferred_paid_through timestamptz;

-- SetMailboxCancel explicitly sets unpaid_cancel. Provider refreshes leave that column alone.
CREATE FUNCTION store_guard_pending_resume() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'A mailbox resume payment is in progress. Try again after it completes.'
        USING ERRCODE = '55P03';
END $$;

CREATE TRIGGER store_guard_pending_resume
    BEFORE UPDATE OF unpaid_cancel ON store_mailboxes
    FOR EACH ROW WHEN (OLD.pending_charge_key LIKE 'store:month:resume:%'
        AND NEW.cancels_at IS NOT NULL AND NOT NEW.unpaid_cancel)
    EXECUTE FUNCTION store_guard_pending_resume();

-- Both backend versions grant paid invoices through this ledger. Commit the resume debit with its grant.
CREATE FUNCTION store_apply_resume_payment() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    payment record;
    debit_key text;
    due bigint;
    remaining bigint;
BEGIN
    SELECT c.charge_key, c.description, m.pending_charge_micros
    INTO payment
    FROM credit_auto_topup_attempts c
    JOIN store_mailboxes m ON m.organization_id = c.organization_id
        AND c.charge_key = 'store:card:' || m.pending_charge_key
    WHERE c.organization_id = NEW.org_id AND c.kind = 'store'
        AND c.invoice_id <> '' AND c.invoice_id = substr(NEW.idempotency_key, length(NEW.org_id::text || ':invoice:') + 1)
        AND c.amount_micro = NEW.amount_micro AND m.pending_charge_key LIKE 'store:month:resume:%'
        AND m.status NOT IN ('cancelled', 'failed') AND (m.cancels_at IS NULL OR m.cancels_at > clock_timestamp())
    FOR UPDATE OF m;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    debit_key := NEW.org_id::text || ':' || substr(payment.charge_key, length('store:card:') + 1);
    IF EXISTS (SELECT 1 FROM credit_ledger_transactions WHERE org_id = NEW.org_id
               AND idempotency_key IN (debit_key, debit_key || ':refund')) THEN
        RETURN NULL;
    END IF;
    -- The workspace share above the card amount is already held under the same reservation.
    due := payment.pending_charge_micros + COALESCE((SELECT amount_micro FROM credit_ledger_transactions
        WHERE org_id = NEW.org_id AND idempotency_key = debit_key || ':funds'), 0);
    IF due <= 0 OR due > NEW.amount_micro THEN
        RETURN NULL;
    END IF;
    UPDATE credit_ledger SET purchased_micro = purchased_micro - due, mailbox_renewal_debited_at = NULL, updated_at = now()
        WHERE org_id = NEW.org_id RETURNING purchased_micro INTO STRICT remaining;
    INSERT INTO credit_ledger_transactions
        (org_id, amount, balance_after, reason, cost_micro, amount_micro, balance_after_micro,
         purchased_delta_micro, purchased_balance_after_micro, idempotency_key, created_at)
    VALUES (NEW.org_id, 0, 0, payment.description, due, -due, NEW.balance_after_micro, -due, remaining, debit_key,
            GREATEST(clock_timestamp(), NEW.created_at + interval '1 microsecond'));
    PERFORM pg_notify('store_resume_paid', '');
    RETURN NULL;
END $$;

CREATE TRIGGER store_apply_resume_payment
    AFTER INSERT ON credit_ledger_transactions
    FOR EACH ROW WHEN (NEW.reason = 'store_card_charge' AND NEW.amount_micro > 0
        AND NEW.idempotency_key LIKE NEW.org_id::text || ':invoice:%')
    EXECUTE FUNCTION store_apply_resume_payment();

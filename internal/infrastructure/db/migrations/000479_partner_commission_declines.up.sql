SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '10s';

-- decline_by is set while Tolt still has to decline the commission, and bounds the retries.
ALTER TABLE public.organization_tolt_payments
    ADD COLUMN decline_reason text CHECK (decline_reason IN ('email', 'card', 'tax_id', 'address', 'dispute')),
    ADD COLUMN decline_by timestamptz;

CREATE INDEX organization_tolt_pending_declines ON public.organization_tolt_payments (decline_by)
    WHERE decline_by IS NOT NULL;

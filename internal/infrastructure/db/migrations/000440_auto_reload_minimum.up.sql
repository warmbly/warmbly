-- A small top-up can cover a larger trigger because it adds to the existing balance.
ALTER TABLE public.org_ai_settings
    DROP CONSTRAINT org_ai_settings_auto_reload_shape,
    ADD CONSTRAINT org_ai_settings_auto_reload_shape CHECK (
        (auto_reload_amount_micro >= 10000000 OR auto_reload_amount_micro > auto_reload_threshold_micro)
        AND auto_reload_monthly_limit_micro >= auto_reload_amount_micro
    ) NOT VALID;

-- Clear on the next non-renewal spend. An older pending reload cannot fund a paid bill twice.
ALTER TABLE public.credit_ledger
    ADD COLUMN mailbox_renewal_debited_at timestamptz;

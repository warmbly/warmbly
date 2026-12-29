-- Refuse a downgrade that would invalidate saved billing choices.
ALTER TABLE public.org_ai_settings
    DROP CONSTRAINT org_ai_settings_auto_reload_shape,
    ADD CONSTRAINT org_ai_settings_auto_reload_shape CHECK (
        auto_reload_amount_micro > auto_reload_threshold_micro
        AND auto_reload_monthly_limit_micro >= auto_reload_amount_micro
    );

ALTER TABLE public.credit_ledger DROP COLUMN mailbox_renewal_debited_at;

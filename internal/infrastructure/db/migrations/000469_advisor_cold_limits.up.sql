-- A second ceiling, independent of the configured cap and owner/provider holds.
ALTER TABLE email_accounts
    ADD COLUMN advisor_cold_cap integer CHECK (advisor_cold_cap >= 0),
    ADD COLUMN advisor_cold_since timestamptz,
    ADD COLUMN advisor_cold_reason text;

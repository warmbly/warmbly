-- Expansion rollback is allowed only before any baselines or extended state exist.
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM twenty_field_baselines LIMIT 1)
       OR EXISTS (SELECT 1 FROM twenty_operation_ledger WHERE identity_token IS NOT NULL OR claim_token IS NOT NULL LIMIT 1)
       OR EXISTS (SELECT 1 FROM twenty_pull_checkpoints WHERE query_revision IS NOT NULL OR last_record_id IS NOT NULL LIMIT 1)
       OR EXISTS (SELECT 1 FROM twenty_target_bindings WHERE schema_fingerprint IS NOT NULL OR configuration_revision <> 1 LIMIT 1)
       OR EXISTS (SELECT 1 FROM twenty_field_bindings WHERE leaf_config IS NOT NULL LIMIT 1) THEN
        RAISE EXCEPTION 'cannot roll back Twenty sync expansion while extended state is populated';
    END IF;
END $$;

DROP TABLE IF EXISTS twenty_field_baselines;
DROP INDEX IF EXISTS idx_twenty_operation_active_identity;
DROP INDEX IF EXISTS idx_twenty_operation_claim_expiry;
DROP INDEX IF EXISTS idx_twenty_field_baselines_remote;
DROP INDEX IF EXISTS idx_twenty_field_baselines_conflict;

ALTER TABLE twenty_pull_checkpoints DROP CONSTRAINT IF EXISTS twenty_pull_checkpoints_object_kind_check;
ALTER TABLE twenty_pull_checkpoints
    ADD CONSTRAINT twenty_pull_checkpoints_object_kind_check
    CHECK (object_kind IN ('person', 'company', 'opportunity', 'task', 'note'));
ALTER TABLE twenty_operation_ledger DROP CONSTRAINT IF EXISTS twenty_operation_ledger_object_kind_check;
ALTER TABLE twenty_operation_ledger
    ADD CONSTRAINT twenty_operation_ledger_object_kind_check
    CHECK (object_kind IN ('person', 'company', 'opportunity', 'task', 'note'));

ALTER TABLE twenty_pull_checkpoints
    DROP COLUMN IF EXISTS query_revision,
    DROP COLUMN IF EXISTS last_updated_at,
    DROP COLUMN IF EXISTS last_record_id,
    DROP COLUMN IF EXISTS restart_count;
ALTER TABLE twenty_operation_ledger
    DROP COLUMN IF EXISTS identity_token,
    DROP COLUMN IF EXISTS claim_token,
    DROP COLUMN IF EXISTS claim_expires_at;
ALTER TABLE twenty_field_bindings DROP COLUMN IF EXISTS leaf_config;
ALTER TABLE twenty_target_bindings
    DROP COLUMN IF EXISTS configuration_revision,
    DROP COLUMN IF EXISTS schema_fingerprint;

-- Expand Twenty state for resumable, generation-fenced synchronization.
-- All additions are nullable or defaulted so 465-era readers remain compatible.

ALTER TABLE twenty_target_bindings
    ADD COLUMN IF NOT EXISTS configuration_revision bigint NOT NULL DEFAULT 1 CHECK (configuration_revision > 0),
    ADD COLUMN IF NOT EXISTS schema_fingerprint text;

ALTER TABLE twenty_field_bindings
    ADD COLUMN IF NOT EXISTS leaf_config jsonb;

ALTER TABLE twenty_operation_ledger
    ADD COLUMN IF NOT EXISTS identity_token text,
    ADD COLUMN IF NOT EXISTS claim_token uuid,
    ADD COLUMN IF NOT EXISTS claim_expires_at timestamptz;

ALTER TABLE twenty_operation_ledger DROP CONSTRAINT IF EXISTS twenty_operation_ledger_object_kind_check;
ALTER TABLE twenty_operation_ledger
    ADD CONSTRAINT twenty_operation_ledger_object_kind_check
    CHECK (object_kind IN ('person', 'company', 'opportunity', 'task', 'note', 'task_target', 'note_target'));

CREATE UNIQUE INDEX IF NOT EXISTS idx_twenty_operation_active_identity
    ON twenty_operation_ledger (organization_id, generation, object_kind, identity_token)
    WHERE identity_token IS NOT NULL
      AND state IN ('prepared', 'dispatched_unknown', 'remote_identified');

CREATE INDEX IF NOT EXISTS idx_twenty_operation_claim_expiry
    ON twenty_operation_ledger (claim_expires_at)
    WHERE claim_expires_at IS NOT NULL;

ALTER TABLE twenty_pull_checkpoints
    ADD COLUMN IF NOT EXISTS query_revision bigint,
    ADD COLUMN IF NOT EXISTS last_updated_at timestamptz,
    ADD COLUMN IF NOT EXISTS last_record_id uuid,
    ADD COLUMN IF NOT EXISTS restart_count integer NOT NULL DEFAULT 0 CHECK (restart_count >= 0);

ALTER TABLE twenty_pull_checkpoints DROP CONSTRAINT IF EXISTS twenty_pull_checkpoints_object_kind_check;
ALTER TABLE twenty_pull_checkpoints
    ADD CONSTRAINT twenty_pull_checkpoints_object_kind_check
    CHECK (object_kind IN ('members', 'person', 'company', 'opportunity', 'task', 'note', 'task_target', 'note_target'));

CREATE TABLE twenty_field_baselines (
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    generation bigint NOT NULL CHECK (generation > 0),
    binding_id uuid NOT NULL REFERENCES twenty_field_bindings (id) ON DELETE CASCADE,
    local_record_id uuid NOT NULL,
    leaf_key text NOT NULL,
    remote_id uuid NOT NULL,
    binding_revision bigint NOT NULL CHECK (binding_revision > 0),
    present boolean NOT NULL,
    is_null boolean NOT NULL,
    normalized_value jsonb,
    conflict boolean NOT NULL DEFAULT false,
    observed_at timestamptz NOT NULL DEFAULT NOW(),
    PRIMARY KEY (organization_id, generation, binding_id, local_record_id, leaf_key)
);

CREATE INDEX idx_twenty_field_baselines_remote
    ON twenty_field_baselines (organization_id, generation, binding_id, remote_id);

CREATE INDEX idx_twenty_field_baselines_conflict
    ON twenty_field_baselines (organization_id, generation, conflict)
    WHERE conflict;

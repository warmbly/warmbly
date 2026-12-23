-- Twenty joins the existing CRM mirror as an immutable, generation-fenced target.
-- The provider remains dormant until a verified target binding exists.

DO $$
DECLARE
    c record;
BEGIN
    FOR c IN
        SELECT con.conname, rel.relname
        FROM pg_constraint con
        JOIN pg_class rel ON rel.oid = con.conrelid
        JOIN pg_namespace ns ON ns.oid = rel.relnamespace
        WHERE con.contype = 'c'
          AND ns.nspname = current_schema()
          AND rel.relname IN ('crm_settings', 'crm_external_links', 'crm_contact_records', 'crm_owners', 'crm_sync_jobs', 'crm_sync_cursors')
          AND pg_get_constraintdef(con.oid) LIKE '%provider%'
    LOOP
        EXECUTE format('ALTER TABLE %I DROP CONSTRAINT %I', c.relname, c.conname);
    END LOOP;
END $$;

ALTER TABLE crm_settings
    ADD CONSTRAINT crm_settings_provider_check CHECK (provider IN ('native', 'hubspot', 'pipedrive', 'twenty'));
ALTER TABLE crm_external_links
    ADD CONSTRAINT crm_external_links_provider_check CHECK (provider IN ('hubspot', 'pipedrive', 'twenty'));
ALTER TABLE crm_contact_records
    ADD CONSTRAINT crm_contact_records_provider_check CHECK (provider IN ('hubspot', 'pipedrive', 'twenty'));
ALTER TABLE crm_owners
    ADD CONSTRAINT crm_owners_provider_check CHECK (provider IN ('hubspot', 'pipedrive', 'twenty'));
ALTER TABLE crm_sync_jobs
    ADD CONSTRAINT crm_sync_jobs_provider_check CHECK (provider IN ('hubspot', 'pipedrive', 'twenty'));
ALTER TABLE crm_sync_cursors
    ADD CONSTRAINT crm_sync_cursors_provider_check CHECK (provider IN ('hubspot', 'pipedrive', 'twenty'));

CREATE TABLE twenty_target_bindings (
    organization_id uuid PRIMARY KEY REFERENCES organizations (id) ON DELETE CASCADE,
    connection_id uuid REFERENCES integration_connections (id) ON DELETE SET NULL,
    origin text NOT NULL,
    workspace_identity text NOT NULL,
    generation bigint NOT NULL DEFAULT 1 CHECK (generation > 0),
    state text NOT NULL DEFAULT 'pending_verification'
        CHECK (state IN ('pending_verification', 'active', 'blocked')),
    created_at timestamptz NOT NULL DEFAULT NOW(),
    updated_at timestamptz NOT NULL DEFAULT NOW(),
    UNIQUE (organization_id, connection_id)
);

CREATE INDEX idx_twenty_target_bindings_connection
    ON twenty_target_bindings (connection_id);

CREATE TABLE twenty_field_bindings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    provider_object_id uuid NOT NULL,
    provider_field_id uuid NOT NULL,
    local_entity text NOT NULL CHECK (local_entity IN ('contact', 'company', 'deal')),
    local_field text NOT NULL,
    provider_type text NOT NULL,
    direction text NOT NULL CHECK (direction IN ('push', 'pull', 'both')),
    clear_policy text NOT NULL DEFAULT 'never' CHECK (clear_policy IN ('never', 'explicit')),
    state text NOT NULL DEFAULT 'pending' CHECK (state IN ('active', 'blocked', 'pending')),
    revision bigint NOT NULL DEFAULT 1 CHECK (revision > 0),
    label text NOT NULL DEFAULT '',
    api_name text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT NOW(),
    updated_at timestamptz NOT NULL DEFAULT NOW(),
    UNIQUE (organization_id, local_entity, local_field),
    UNIQUE (organization_id, provider_object_id, provider_field_id)
);

CREATE INDEX idx_twenty_field_bindings_org_state
    ON twenty_field_bindings (organization_id, state);

CREATE TABLE twenty_operation_ledger (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    generation bigint NOT NULL CHECK (generation > 0),
    configuration_revision bigint NOT NULL CHECK (configuration_revision > 0),
    object_kind text NOT NULL CHECK (object_kind IN ('person', 'company', 'opportunity', 'task', 'note')),
    local_operation_id uuid NOT NULL,
    state text NOT NULL CHECK (state IN ('prepared', 'dispatched_unknown', 'remote_identified', 'completed', 'needs_review')),
    external_id uuid,
    phase text NOT NULL DEFAULT '',
    last_error_code text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT NOW(),
    updated_at timestamptz NOT NULL DEFAULT NOW(),
    UNIQUE (organization_id, generation, object_kind, local_operation_id)
);

CREATE INDEX idx_twenty_operation_ledger_review
    ON twenty_operation_ledger (organization_id, state, updated_at DESC);

CREATE TABLE twenty_pull_checkpoints (
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    generation bigint NOT NULL CHECK (generation > 0),
    object_kind text NOT NULL CHECK (object_kind IN ('person', 'company', 'opportunity', 'task', 'note')),
    window_lower timestamptz,
    window_upper timestamptz,
    next_cursor text,
    completed_through timestamptz,
    lease_token uuid,
    lease_until timestamptz,
    updated_at timestamptz NOT NULL DEFAULT NOW(),
    PRIMARY KEY (organization_id, generation, object_kind)
);

CREATE INDEX idx_twenty_pull_checkpoints_active
    ON twenty_pull_checkpoints (organization_id, updated_at DESC);
